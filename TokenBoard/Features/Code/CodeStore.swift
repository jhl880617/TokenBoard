import Foundation
import Observation
import SwiftUI
#if canImport(UIKit)
import UIKit
import ImageIO

/// 为提交/推送等流式 RPC 申请后台保活窗口，降低锁屏或切后台时被系统立刻挂起断开的概率。
private final class GitBackgroundTaskToken: @unchecked Sendable {
    private let lock = NSLock()
    private var id: UIBackgroundTaskIdentifier = .invalid

    init(name: String) {
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        lock.withLock { id = taskID }
    }

    func end() {
        let taskID = lock.withLock { () -> UIBackgroundTaskIdentifier in
            let current = id
            id = .invalid
            return current
        }
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }
}
#endif

@Observable
@MainActor
final class CodeStore {
    /// 连接相位（绿点/红点/重连中的唯一依据）。
    var linkPhase: CodeLinkPhase = .offline
    var hostStatus: CodeHostStatus?
    var activeRouteLabel: String = "未连接"
    var isRefreshing = false
    var statusError: String?

    /// Mac 端 tbcode 网关探测态与远程启动 T3 状态。
    var macGatewayState: MacT3GatewayReachability = .unknown
    var isLaunchingT3 = false
    var isRepairingT3 = false
    var t3LaunchError: String?
    private var macProbeTask: Task<Void, Never>?
    private var lastMacProbeAt: Date = .distantPast

    var connectionState: CodeConnectionState {
        if isLaunchingT3 { return .launchingT3 }
        if linkPhase == .connected { return .connected }
        if linkPhase == .noNetwork { return .noNetwork }

        if isConfigured, case .failed(let message) = linkPhase, Self.isAuthFailureMessage(message) {
            return .authInvalid(canAutoRepair: macGatewayState.isOnline, detail: message)
        }
        if case .online(let gateway) = macGatewayState {
            if !gateway.installed { return .t3NotInstalled }
            if gateway.launching { return .launchingT3 }
            if !gateway.running {
                return .macConnectedT3Stopped(
                    canLaunch: gateway.canLaunch,
                    quarantined: gateway.quarantined == true
                )
            }
        }
        if !isConfigured { return .unconfigured }
        switch linkPhase {
        case .connected:
            return .connected
        case .noNetwork:
            return .noNetwork
        case .connecting:
            return .connecting
        case .reconnecting(let attempt):
            if case .unreachable = macGatewayState, attempt >= 2 {
                return .macOffline
            }
            return .reconnecting(attempt: attempt)
        case .failed, .offline:
            return .macOffline
        }
    }

    private static func isAuthFailureMessage(_ message: String) -> Bool {
        message.contains("401") || message.contains("403") || message.contains("鉴权") || message.contains("令牌")
    }

    private(set) var indexRevision: UInt64 = 0
    var sessions: [CodeSessionSummary] = [] {
        didSet { indexRevision &+= 1 }
    }
    var projects: [CodeProject] = [] {
        didSet { indexRevision &+= 1 }
    }
    var scheduledTasks: [CodeScheduledTask] = []
    var scheduledTaskError: String?
    var archivedSessions: [CodeSessionSummary] = []
    /// 按父会话 ID 索引的子代理会话列表（与 T3 lineage.parentThreadId 同步）。
    var subagentsByParent: [String: [CodeSessionSummary]] = [:]
    /// T3 全局设置：限额重置后自动继续。
    var autoResumeLimitedThreads: Bool = false
    /// T3 全局设置：建议下一条提示词（对齐 T3 默认值 true）。
    var promptSuggestionsEnabled: Bool = true
    /// 当前会话的建议下一条提示词。
    var activePromptSuggestion: CodePromptSuggestion?
    var dismissedPromptSuggestionRunID: String?
    /// 当前会话是否有可回滚的检查点。
    var canRollbackActiveSession: Bool = false
    /// 工作流状态计数与列表。
    var workflowCounts = CodeWorkflowCounts()
    var workflowRuns: [CodeWorkflowRun] = []
    var workflowQuestions: [CodeWorkflowQuestion] = []
    var workflowError: String?
    var isUpdatingLimitRecovery = false
    var activeSession: CodeSessionSummary?

    func subagents(for parentID: String) -> [CodeSessionSummary] {
        subagentsByParent[parentID] ?? []
    }

    func sessionSummary(for id: String) -> CodeSessionSummary? {
        if let active = activeSession, active.id == id { return active }
        if let found = sessions.first(where: { $0.id == id }) { return found }
        if let found = archivedSessions.first(where: { $0.id == id }) { return found }
        for list in subagentsByParent.values {
            if let found = list.first(where: { $0.id == id }) { return found }
        }
        return nil
    }
    @ObservationIgnored private var suppressTimelineGroupRebuild = false
    @ObservationIgnored private var timelineRevision: UInt64 = 0
    // 尾部追加和最后一组的流式更新可以复用已查找的前缀。
    @ObservationIgnored private(set) var searchHistoryRevision: UInt64 = 0
    @ObservationIgnored private var timelineGroupIndex = CodeTimelineGroupIndex()
    var timeline: [CodeTimelineItem] = [] {
        didSet {
            timelineRevision &+= 1
            guard !suppressTimelineGroupRebuild else { return }
            searchHistoryRevision &+= 1
            timelineGroups = CodeTimelineGroup.build(from: timeline)
            timelineGroupIndex = CodeTimelineGroupIndex(groups: timelineGroups)
        }
    }
    private(set) var timelineGroups: [CodeTimelineGroup] = []
    private(set) var streamScrollTick: Int = 0
    var pendingApprovals: [CodeApprovalRequest] = []
    var queuedRuns: [CodeQueuedRun] = []
    /// 离线 / 未连接 / 附件未上传完时的本地待发件箱（持久化，重连后自动补发）。
    var pendingSubmissions: [CodePendingSubmission] = []
    private var attachmentDrafts: [String: [CodeAttachmentUpload]] = [:]
    private(set) var uploadPercent: [UUID: Int] = [:]
    private var uploadRetries: [UUID: Int] = [:]
    private typealias UploadReceipt = (attachmentId: String, sizeBytes: Int)
    @ObservationIgnored private var uploads: [UUID: Task<UploadReceipt, Error>] = [:]
    /// 提示词暂存箱（Prompt Stash）。
    var stashedPrompts: [CodeStashedPrompt] = []
    private var pendingSubmissionsKey: String { "code.pendingSubmissions.v1" + "." + diskCache.scope }
    private var promptStashKey: String { "code.promptStash.v1" + "." + diskCache.scope }
    @ObservationIgnored private var pendingFlushTask: Task<Void, Never>?
    @ObservationIgnored private var pendingWriteTask: Task<Bool, Never>?
    @ObservationIgnored private var pendingRetryCount = 0
    var availableCommands: [CodeSlashCommand] = []
    private var modelCatalog = CodeModelCatalog(models: [], favorites: [])
    func readyEngines(project: String?) -> [CodeEngineStatus] {
        modelCatalog.readyEngines(hostStatus?.engines ?? [], project: project)
    }

    func defaultEngine(project: String?) -> String? {
        modelCatalog.selection(for: project)?.t3String("instanceId")
    }

    func defaultModel(for engine: String?, project: String?) -> CodeModelOption? {
        guard let engine, !engine.isEmpty else { return nil }
        if let choice = modelCatalog.selection(for: project),
           choice.t3String("instanceId") == engine,
           let slug = choice.t3String("model"),
           let matched = modelCatalog.visible(engine).first(where: { $0.matchesModelID(slug) }) {
            return matched
        }
        return modelCatalog.preferred(engine)
    }

    func defaultThinking(for engine: String?, project: String?) -> String? {
        guard let engine, !engine.isEmpty,
              let choice = modelCatalog.selection(for: project),
              choice.t3String("instanceId") == engine else {
            return nil
        }
        let matchedModel = defaultModel(for: engine, project: project)
        let reasoningId = matchedModel?.reasoningDescriptor?.id
        return T3Mapping.thinkingLevel(selection: choice, reasoningOptionId: reasoningId)
    }

    func defaultModelOptions(for engine: String?, project: String?) -> [String: CodeJSONValue] {
        guard let engine, !engine.isEmpty,
              let choice = modelCatalog.selection(for: project),
              choice.t3String("instanceId") == engine else {
            return [:]
        }
        let matchedModel = defaultModel(for: engine, project: project)
        let reasoningId = matchedModel?.reasoningDescriptor?.id
        return T3Mapping.modelOptions(selection: choice, reasoningOptionId: reasoningId) ?? [:]
    }
    func models(for engine: String?, retaining current: String? = nil) -> [CodeModelOption] {
        modelCatalog.visible(engine, retaining: current)
    }
    func allModelsHidden(for engine: String) -> Bool {
        modelCatalog.allHidden(engine)
    }
    func model(_ id: String?, engine: String?) -> CodeModelOption? {
        guard let id else { return nil }
        return modelCatalog.models.first { $0.provider == engine && $0.matchesModelID(id) }
    }
    /// 与 T3 `settings.favorites` 双向同步的收藏模型列表（单一数据源，不再维护独立本地收藏）。
    var favoriteModels: [CodeFavoriteModel] = []
    var favoriteSyncError: String?
    var availableRuntimeModes: [String] = []
    var availableInteractionModes: [String] = []
    var gitSummary: CodeGitSummary?
    /// 列表行里的 +N −M：按 cwd（worktree）缓存，多个会话共用同一个工作区。
    private(set) var workingTreeStats: [String: CodeTreeStats] = [:]
    @ObservationIgnored private var workingTreeStatsTask: Task<Void, Never>?
    @ObservationIgnored private var workingTreeRefresh = T3WorkingTreeRefreshPlan()

    var latestSeq: Int = 0
    var hasMoreHistory = false
    var isLoadingOlderHistory = false
    var isSessionLoading = false
    var isSubmittingApproval = false
    var isDiffLoading = false
    var currentDiff: CodeDiffResponse?
    var diffError: String?
    var activeVcsStatus: T3VcsStatus?
    var isVcsStatusLoading = false
    var regeneratingTitleSessionIDs: Set<String> = []
    var isRunningGitAction = false
    var gitActionProgress: String?
    var sessionError: String?

    private(set) var draftPreviews: [String: String] = [:]
    private var draftQuotesBySession: [String: [CodeFileQuote]] = [:]
    @ObservationIgnored private var quoteJournalTask: Task<Bool, Never>?
    @ObservationIgnored private var quoteJournalRevision = 0
    private var draftsKey: String { "code.sessionDrafts.v1" + "." + diskCache.scope }

    var workspaces: CodeWorkspacesResponse?
    var isWorkspacesLoading = false
    var isModelsLoading = false
    var configurationVersion: Int = 0

    var searchMatches: [T3ThreadSearchMatch] = []
    var isSearchingThreads = false

    #if DEBUG
    private static var debugModels: [CodeModelOption] {
        if ProcessInfo.processInfo.arguments.contains("--claude-code-single-model-demo") {
            return CodeDemoFixtures.demoModels.filter { $0.fullId == "workbuddy/deepseek-v4.1-flash" }
        }
        return CodeDemoFixtures.demoModels
    }

    var isDebugDemoMode = false
    var isDebugEmptyDemo = false
    var presentDiffSheetForDebug = false
    #endif

    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var promptSuggestionTask: Task<Void, Never>?
    @ObservationIgnored private var workflowCountsTask: Task<Void, Never>?
    @ObservationIgnored private var shellObserverTask: Task<Void, Never>?
    @ObservationIgnored private var linkObserverTask: Task<Void, Never>?
    @ObservationIgnored private var shellSyncTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    @ObservationIgnored private var draftSaveTask: Task<Void, Never>?
    @ObservationIgnored private var resourcesTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastSuccessfulRefreshAt: Date?
    @ObservationIgnored private var streamingAssistantID: String?
    /// 流式输出增量缓冲（35ms 合并一次写入，避免每个 token 都触发全页 Markdown 重排）。
    @ObservationIgnored private var pendingTextDeltas: [String: String] = [:]
    @ObservationIgnored private var pendingThinkingDeltas: [String: String] = [:]
    @ObservationIgnored private var pendingDeltaOrder: [String] = []
    @ObservationIgnored private var pendingDeltaTimestamps: [String: String] = [:]
    @ObservationIgnored private var deltaFlushTask: Task<Void, Never>?
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var hasPendingShellSync = false
    @ObservationIgnored private var sessionLoadGeneration: Int = 0
    private struct TurnItemHydration: Hashable {
        let generation: Int
        let itemID: String
    }
    @ObservationIgnored private var pendingTurnItemHydrations: Set<TurnItemHydration> = []
    @ObservationIgnored private var timelineSyncGeneration: Int = 0
    @ObservationIgnored private var serverConfigurationRevision: UInt64 = 0

    @ObservationIgnored private var liveDrafts: [String: String] = [:]
    @ObservationIgnored private var preparedSessionID: String?
    @ObservationIgnored private var cachedTimelines: [String: [CodeTimelineItem]] = [:]
    @ObservationIgnored private var cachedTimelineGroups: [String: [CodeTimelineGroup]] = [:]
    @ObservationIgnored private var cachedHasMoreHistory: [String: Bool] = [:]
    @ObservationIgnored private var cachedTimelineOrder: [String] = []
    @ObservationIgnored private var workspaceLoadGeneration = 0
    @ObservationIgnored private var defaultWorkspaces: (fetchTime: Date, value: CodeWorkspacesResponse)?
    @ObservationIgnored private var attachmentCache: [String: Data] = [:]

    private static var currentHost: String {
        T3Settings.environmentId.isEmpty ? T3Settings.baseURLText : T3Settings.environmentId
    }
    @ObservationIgnored private var diskCache = CodeDiskCache(host: CodeStore.currentHost)

    // 旧版没有主机命名空间。只认领当前 T3 列表明确包含的会话，旧队列不自动重发。
    private func restoreLegacyDrafts(knownIDs: Set<String>) {
        let prefs = UserDefaults.standard
        let marker = "code.legacyDrafts.v1." + diskCache.scope
        guard !knownIDs.isEmpty, !prefs.bool(forKey: marker) else { return }
        if let drafts = prefs.dictionary(forKey: "code.sessionDrafts.v1") as? [String: String] {
            for (id, text) in drafts where knownIDs.contains(id) && liveDrafts[id] == nil {
                liveDrafts[id] = text
                draftPreviews[id] = Self.makeDraftPreview(text)
            }
            prefs.set(liveDrafts, forKey: draftsKey)
        }
        if let data = prefs.data(forKey: "code.pendingSubmissions.v1"),
           let entries = try? JSONDecoder().decode([CodePendingSubmission].self, from: data) {
            for var entry in entries where knownIDs.contains(entry.sessionID) &&
                !pendingSubmissions.contains(where: { $0.id == entry.id }) {
                entry.status = .failed("升级前的待发消息，请核对后重试。")
                pendingSubmissions.append(entry)
            }
            persistPendingSubmissions()
        }
        if let data = prefs.data(forKey: "code.promptStash.v1"),
           let entries = try? JSONDecoder().decode([CodeStashedPrompt].self, from: data) {
            let allowUnbound = prefs.string(forKey: "code.legacyUnboundHost") ?? diskCache.scope
            prefs.set(allowUnbound, forKey: "code.legacyUnboundHost")
            for entry in entries where entry.sessionID.map(knownIDs.contains) ?? (allowUnbound == diskCache.scope) {
                if !stashedPrompts.contains(where: { $0.id == entry.id }) { stashedPrompts.append(entry) }
            }
            persistStashedPrompts()
        }
        prefs.set(true, forKey: marker)
    }

    private func restoreLocalState() {
        for task in uploads.values { task.cancel() }
        uploads = [:]
        uploadPercent = [:]
        uploadRetries = [:]
        attachmentDrafts = [:]
        pendingSubmissions = []
        stashedPrompts = []
        liveDrafts = UserDefaults.standard.dictionary(forKey: draftsKey) as? [String: String] ?? [:]
        draftQuotesBySession = T3FileQuoteDraftJournal.load(scope: diskCache.scope)
        draftPreviews = liveDrafts.compactMapValues(Self.makeDraftPreview)
        do {
            let file = T3OutboxJournal.fileURL(scope: diskCache.scope)
            // Fall back to the old store only when there is no new journal at all.
            let older = { UserDefaults.standard.data(forKey: self.pendingSubmissionsKey)
                .flatMap { try? JSONDecoder().decode([CodePendingSubmission].self, from: $0) } }
            let saved = try T3OutboxJournal.loadSnapshot(at: file)
            attachmentDrafts = saved?.drafts ?? [:]
            var entries = saved?.entries ?? older() ?? []
            for index in entries.indices { entries[index].restoreForDelivery() }
            pendingSubmissions = entries
        } catch {
            // A damaged or inaccessible file isn't a reason to replay a superseded copy.
            sessionError = "无法读取待发消息，请稍后重试。"
        }
        if let rawStash = UserDefaults.standard.data(forKey: promptStashKey),
           let decoded = try? JSONDecoder().decode([CodeStashedPrompt].self, from: rawStash) {
            stashedPrompts = decoded
        }
    }

    init() {
        restoreLocalState()
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-code-empty-demo") {
            isDebugEmptyDemo = true
        } else if args.contains("--claude-code-demo") || args.contains("--claude-code-session-demo") || args.contains("--claude-code-diff-demo") {
            isDebugDemoMode = true
            hostStatus = CodeDemoFixtures.demoHostStatus
            favoriteModels = CodeDemoFixtures.demoFavoriteModels
            activeRouteLabel = "Tailscale"
            sessions = CodeDemoFixtures.demoSessions
            projects = CodeDemoFixtures.demoProjects
            for index in sessions.indices {
                sessions[index].projectId = projects.first { $0.title == sessions[index].projectName }?.id
            }
            if args.contains("--claude-code-session-demo") || args.contains("--claude-code-diff-demo") {
                activeSession = CodeDemoFixtures.demoSessions.first
                timeline = CodeDemoFixtures.demoTimeline
                pendingApprovals = [CodeDemoFixtures.demoApproval]
                availableCommands = CodeDemoFixtures.demoCommands
                modelCatalog = CodeModelCatalog(models: Self.debugModels, favorites: CodeDemoFixtures.demoFavoriteModels)
                currentDiff = CodeDemoFixtures.demoDiff
                gitSummary = CodeGitSummary(isGitRepo: true, branch: "main", added: 51, removed: 12, changedFiles: 3)
                presentDiffSheetForDebug = args.contains("--claude-code-diff-demo")
            }
        }
        #endif
        var isDemo = false
        #if DEBUG
        isDemo = isDebugDemoMode || isDebugEmptyDemo
        #endif
        if !isDemo { restoreIndex() }
    }

    private func restoreIndex() {
        guard T3Settings.isConfigured else { return }
        let revision = indexRevision
        Task { [weak self, diskCache] in
            guard let snapshot = await diskCache.loadIndex(), let self, self.diskCache === diskCache,
                  self.indexRevision == revision, self.hostStatus == nil else { return }
            self.sessions = snapshot.sessions
            self.projects = snapshot.projects
            self.archivedSessions = snapshot.archivedSessions
            self.hostStatus = snapshot.hostStatus
        }
    }

    var isConfigured: Bool {
        _ = configurationVersion
        #if DEBUG
        if isDebugEmptyDemo { return false }
        if isDebugDemoMode { return true }
        #endif
        return T3Settings.isConfigured
    }

    func markConfigurationUpdated() {
        #if DEBUG
        isDebugEmptyDemo = false
        #endif
        cancelPreload()
        workingTreeStatsTask?.cancel()
        workingTreeStatsTask = nil
        workingTreeRefresh = T3WorkingTreeRefreshPlan()
        let next = CodeDiskCache(host: Self.currentHost)
        if next.scope != diskCache.scope {
            shellSyncTask?.cancel()
            shellSyncTask = nil
            hasPendingShellSync = false
            pendingFlushTask?.cancel()
            pendingFlushTask = nil
            pendingRetryCount = 0
            leaveSession()
            cancelPreload()
            diskCache = next
            sessions = []
            projects = []
            archivedSessions = []
            subagentsByParent = [:]
            autoResumeLimitedThreads = false
            scheduledTasks = []
            scheduledTaskError = nil
            hostStatus = nil
            attachmentCache.removeAll()
            workingTreeStats = [:]
            availableCommands = []
            gitSummary = nil
            lastSuccessfulRefreshAt = nil
            restoreLocalState()
            restoreIndex()
        }
        configurationVersion += 1
        favoriteSyncTask?.cancel()
        favoriteSyncTask = nil
        pendingFavorites.removeAll()
        modelCatalog = CodeModelCatalog(models: [], favorites: [])
        favoriteModels = []
        isModelsLoading = false
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        defaultWorkspaces = nil
        workspaceLoadGeneration += 1
        isWorkspacesLoading = false
        cachedTimelines.removeAll()
        cachedTimelineGroups.removeAll()
        cachedHasMoreHistory.removeAll()
        cachedTimelineOrder.removeAll()
    }

    func notifyConfigurationChanged() {
        markConfigurationUpdated()
        Task {
            await T3CodeBackend.shared.resetRoutePreference()
            await refreshAll()
        }
    }

    var activeSessionTitle: String {
        activeSession?.title ?? "Code 会话"
    }

    private static func makeDraftPreview(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let singleLine = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return singleLine.isEmpty ? nil : singleLine
    }

    func draft(for sessionID: String) -> String {
        liveDrafts[sessionID] ?? ""
    }

    func draftPreview(for sessionID: String) -> String? {
        draftPreviews[sessionID] ?? attachmentDrafts[sessionID]?.first.map { "附件 · " + $0.name }
    }

    func fileQuotes(for sessionID: String) -> [CodeFileQuote] { draftQuotesBySession[sessionID] ?? [] }

    func addFileQuote(_ quote: CodeFileQuote, sessionID: String, version: Int) -> Bool {
        restoreFileQuotes([quote], for: sessionID, version: version)
    }

    /// Returning a queued message to the composer must restore every selected
    /// excerpt or leave the original outbox item untouched.
    func restoreFileQuotes(_ quotes: [CodeFileQuote], for sessionID: String, version: Int) -> Bool {
        if quotes.isEmpty { return true }
        guard configurationVersion == version, activeSession?.id == sessionID, activeSession?.readOnly != true,
              quotes.allSatisfy(\.isValid) else { return false }
        let previous = fileQuotes(for: sessionID)
        var current = previous
        for quote in quotes {
            if current.contains(where: {
                $0.filePath == quote.filePath && $0.firstLine == quote.firstLine &&
                $0.lastLine == quote.lastLine && $0.excerpt == quote.excerpt
            }) { continue }
            current.append(quote)
        }
        guard current != previous else { return true }
        let oldTotal = draftQuotesBySession.values.reduce(0) { $0 + $1.count }
        guard current.count <= CodeFileQuote.limitPerMessage, oldTotal + current.count - previous.count <= 24 else {
            return false
        }
        draftQuotesBySession[sessionID] = current
        persistFileQuoteDrafts()
        return true
    }

    func removeFileQuotes(_ ids: Set<UUID>, for sessionID: String) {
        guard !ids.isEmpty, let old = draftQuotesBySession[sessionID] else { return }
        let next = old.filter { !ids.contains($0.id) }
        guard next != old else { return }
        draftQuotesBySession[sessionID] = next.isEmpty ? nil : next
        persistFileQuoteDrafts()
    }

    private func persistFileQuoteDrafts() {
        let snapshot = draftQuotesBySession
        let scope = diskCache.scope
        let previous = quoteJournalTask
        quoteJournalRevision &+= 1
        let revision = quoteJournalRevision
        let writer = Task.detached(priority: .utility) { () -> Bool in
            _ = await previous?.value
            do {
                try T3FileQuoteDraftJournal.save(snapshot, scope: scope)
                return true
            } catch { return false }
        }
        quoteJournalTask = writer
        Task { [weak self] in
            let saved = await writer.value
            guard !saved, let self, self.diskCache.scope == scope, self.quoteJournalRevision == revision else { return }
            self.sessionError = "无法保存引用草稿，引用仍在当前输入框。"
        }
    }

    /// 输入过程中只更新非观测内存并防抖落盘，绝不触发 SwiftUI 列表或时间线整页重绘。
    func setDraft(_ text: String, for sessionID: String) {
        if text.isEmpty {
            guard liveDrafts.removeValue(forKey: sessionID) != nil else { return }
        } else {
            guard liveDrafts[sessionID] != text else { return }
            liveDrafts[sessionID] = text
        }
        draftSaveTask?.cancel()
        let snapshot = liveDrafts
        let draftsKey = self.draftsKey
        draftSaveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(snapshot, forKey: draftsKey)
        }
    }

    func commitDraft(for sessionID: String) {
        let hadPendingSave = draftSaveTask != nil
        draftSaveTask?.cancel()
        draftSaveTask = nil
        let preview = liveDrafts[sessionID].flatMap(Self.makeDraftPreview)
        var changed = hadPendingSave
        if preview == nil, liveDrafts.removeValue(forKey: sessionID) != nil {
            changed = true
        }
        if draftPreviews[sessionID] != preview {
            changed = true
            if let preview {
                draftPreviews[sessionID] = preview
            } else {
                draftPreviews.removeValue(forKey: sessionID)
            }
        }
        guard changed else { return }
        let snapshot = liveDrafts
        let draftsKey = self.draftsKey
        Task.detached(priority: .utility) {
            UserDefaults.standard.set(snapshot, forKey: draftsKey)
        }
    }

    func clearDraft(for sessionID: String) {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        let removedLive = liveDrafts.removeValue(forKey: sessionID) != nil
        let removedPreview = draftPreviews.removeValue(forKey: sessionID) != nil
        if removedLive || removedPreview {
            UserDefaults.standard.set(liveDrafts, forKey: draftsKey)
        }
    }

    func pruneWhitespaceDraft(for sessionID: String) {
        commitDraft(for: sessionID)
    }

    func flushAllDrafts() {
        draftSaveTask?.cancel()
        draftSaveTask = nil
        if let sid = activeSession?.id {
            let preview = liveDrafts[sid].flatMap(Self.makeDraftPreview)
            if preview == nil {
                liveDrafts.removeValue(forKey: sid)
                draftPreviews.removeValue(forKey: sid)
            } else if draftPreviews[sid] != preview {
                draftPreviews[sid] = preview
            }
        }
        UserDefaults.standard.set(liveDrafts, forKey: draftsKey)
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            let wasBackground = !isForeground
            isForeground = true
            startShellObservation()
            Task {
                await T3CodeBackend.shared.verifyConnectionOnForeground()
                guard isForeground else { return }
                if let sid = activeSession?.id {
                    if streamTask == nil && !isSessionLoading {
                        await openSession(sid)
                    }
                } else if wasBackground {
                    // 从后台恢复时若刚重建连接，绕过 10s 防抖立即同步最新列表。
                    if !linkPhase.isConnected {
                        await refreshAll(silent: true)
                    } else {
                        await refreshAllIfAuto()
                    }
                } else {
                    await refreshAllIfAuto()
                }
            }
        case .inactive:
            // 控制中心 / 通知栏 / 面容弹窗短暂失活时仅落盘草稿，不断开长连接。
            flushAllDrafts()
        case .background:
            isForeground = false
            flushAllDrafts()
            stopEventStream()
            stopShellObservation()
            cancelPreload()
            refreshTask?.cancel()
            refreshTask = nil
            isRefreshing = false
            Task { await T3CodeBackend.shared.handleDidEnterBackground() }
        @unknown default:
            break
        }
    }

    func startShellObservation() {
        guard isConfigured, isForeground, shellObserverTask == nil else { return }
        // 冷启动先显示「正在连接」，不要先闪一下离线红点；演示数据不连网，保持离线文案。
        var isDemo = false
        #if DEBUG
        isDemo = isDebugDemoMode || isDebugEmptyDemo
        #endif
        if linkPhase == .offline, !isDemo { linkPhase = .connecting }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        shellObserverTask = Task { [weak self] in
            let stream = T3CodeBackend.shared.observeShellUpdates()
            for await _ in stream {
                guard let self, !Task.isCancelled else { break }
                self.scheduleShellSync()
            }
        }
        if linkObserverTask == nil {
            linkObserverTask = Task { [weak self] in
                for await phase in T3CodeBackend.shared.observeLinkPhase() {
                    guard let self, !Task.isCancelled else { break }
                    self.applyLinkPhase(phase)
                }
            }
        }
    }

    private func stopShellObservation() {
        shellObserverTask?.cancel()
        shellObserverTask = nil
        shellSyncTask?.cancel()
        shellSyncTask = nil
        linkObserverTask?.cancel()
        linkObserverTask = nil
    }

    /// 状态点只信相位：掉线/重连时立刻清掉缓存的「主机在线」，不再绿着骗人。
    private func applyLinkPhase(_ phase: CodeLinkPhase) {
        let wasConnected = linkPhase.isConnected
        linkPhase = phase
        switch phase {
        case .connected:
            statusError = nil
            t3LaunchError = nil
            isLaunchingT3 = false
            if !wasConnected {
                if !pendingSubmissions.isEmpty {
                    schedulePendingFlush()
                }
                if let sid = activeSession?.id {
                    // 在会话页遇到 T3 抽风/断线后一旦重连成功，自动重新拉取并恢复实时流，无需退出重进。
                    if streamTask != nil, !isSessionLoading, sessionError == nil {
                        // 立即接管新连接上预热的订阅，取消旧事件流的独立退避。
                        startEventStream(for: sid)
                    } else if streamTask == nil || timeline.isEmpty || sessionError != nil {
                        Task { [weak self] in
                            guard let self, self.activeSession?.id == sid, !self.isSessionLoading else { return }
                            await self.openSession(sid)
                        }
                    }
                } else {
                    scheduleShellSync()
                    if sessions.isEmpty || hostStatus == nil {
                        Task { [weak self] in await self?.refreshAll(silent: true) }
                    }
                }
            }
        case .connecting:
            statusError = nil
        case .reconnecting:
            activeRouteLabel = "重连中"
            scheduleMacGatewayProbe(force: false)
        case .failed(let message):
            hostStatus = nil
            activeRouteLabel = "未连接"
            statusError = message
            scheduleMacGatewayProbe(force: true)
        case .noNetwork:
            hostStatus = nil
            activeRouteLabel = "无网络"
        case .offline:
            hostStatus = nil
            activeRouteLabel = "未连接"
            if isConfigured {
                scheduleMacGatewayProbe(force: false)
            }
        }
    }

    /// 轻量后台探测 Mac 端 tbcode 网关，区分「Mac 离线」与「Mac 在线但 T3 未启动」。
    func scheduleMacGatewayProbe(force: Bool = false) {
        guard MacT3GatewayClient.isConfigured else {
            macGatewayState = .unconfigured
            return
        }
        if !force, Date().timeIntervalSince(lastMacProbeAt) < 4 { return }
        guard macProbeTask == nil else { return }
        lastMacProbeAt = Date()
        macProbeTask = Task { [weak self] in
            defer { self?.macProbeTask = nil }
            let result = await MacT3GatewayClient.fetchStatus()
            guard let self, !Task.isCancelled else { return }
            self.macGatewayState = result
        }
    }

    func probeMacGatewayStatus(force: Bool = false) async {
        guard MacT3GatewayClient.isConfigured else {
            macGatewayState = .unconfigured
            return
        }
        if !force, Date().timeIntervalSince(lastMacProbeAt) < 4 { return }
        lastMacProbeAt = Date()
        macGatewayState = await MacT3GatewayClient.fetchStatus()
    }

    /// 通过 Mac 端 tbcode 网关远程启动 T3 Code，并在就绪后自动配对/重连。
    func launchRemoteT3AndConnect() async {
        guard !isLaunchingT3 else { return }
        isLaunchingT3 = true
        t3LaunchError = nil
        let result = await MacT3GatewayClient.launchT3()
        if let st = result.status {
            macGatewayState = .online(st)
        }
        if result.ok {
            if !T3Settings.isConfigured {
                let paired = await T3AutoPairing.pairFromGatewayIfNeeded()
                if paired {
                    notifyConfigurationChanged()
                }
            }
            isLaunchingT3 = false
            await forceReconnectNow()
        } else {
            t3LaunchError = result.error ?? "启动 Mac 上的 T3 失败，请稍后重试。"
            isLaunchingT3 = false
        }
    }

    /// T3 凭据失效（401/403）或已连接 Mac 且 T3 就绪时，通过 tbcode 网关静默重签配对码。
    func repairT3FromGateway() async {
        guard !isRepairingT3 else { return }
        isRepairingT3 = true
        t3LaunchError = nil
        let ok = await MacT3GatewayClient.forcePairFromGateway()
        isRepairingT3 = false
        if ok {
            notifyConfigurationChanged()
            await forceReconnectNow()
        } else {
            t3LaunchError = "自动重新配对失败，请前往连接设置重新扫码。"
        }
    }

    /// 用户手动点「重试」时，立刻丢弃旧连接池并重建连接与数据。
    func forceReconnectNow() async {
        guard isConfigured else {
            await probeMacGatewayStatus(force: true)
            return
        }
        statusError = nil
        t3LaunchError = nil
        scheduleMacGatewayProbe(force: true)
        // 恢复后由 applyLinkPhase 统一重开当前会话或同步列表。
        stopEventStream()
        startShellObservation()
        _ = await T3CodeBackend.shared.reconnect()
    }

    private func scheduleShellSync() {
        hasPendingShellSync = true
        guard shellSyncTask == nil else { return }
        let delayMs = activeSession == nil ? 80 : 600
        shellSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.shellSyncTask = nil
            await self.syncFromShellCache()
        }
    }

    private func syncFromShellCache() async {
        hasPendingShellSync = false
        let version = configurationVersion
        guard let snapshot = await T3CodeBackend.shared.currentCachedShellSnapshot(),
              version == configurationVersion else { return }
        if let catalog = snapshot.catalog { applyCatalog(catalog) }
        let previousCount = sessions.count
        let presentation = snapshot.presentation
        let nextSessions = presentation.list.sessions
        let nextSubagents = presentation.list.subagentsByParent ?? [:]
        let sessionsChanged = sessions != nextSessions
        let projectsChanged = presentation.list.projects.map { $0 != projects } ?? false

        if hostStatus != presentation.status { hostStatus = presentation.status }
        if activeRouteLabel != snapshot.route { activeRouteLabel = snapshot.route }
        if sessionsChanged { sessions = nextSessions }
        if subagentsByParent != nextSubagents { subagentsByParent = nextSubagents }
        if autoResumeLimitedThreads != snapshot.autoResumeLimitedThreads {
            autoResumeLimitedThreads = snapshot.autoResumeLimitedThreads
        }
        if promptSuggestionsEnabled != snapshot.promptSuggestionsEnabled {
            promptSuggestionsEnabled = snapshot.promptSuggestionsEnabled
            if !promptSuggestionsEnabled {
                stopPromptSuggestionObservation()
            } else if let sid = activeSession?.id, promptSuggestionTask == nil {
                startPromptSuggestionObservation(for: sid)
            }
        }
        if let nextProjects = presentation.list.projects, nextProjects != projects {
            projects = nextProjects
        }
        if var active = activeSession, let latest = presentation.byID[active.id] {
            active.subagentCount = latest.subagentCount
            active.runningSubagentCount = latest.runningSubagentCount
            active.listStatus = latest.listStatus
            active.lastErrorClass = latest.lastErrorClass
            active.usageLimitResetAt = latest.usageLimitResetAt
            active.limitRecovery = latest.limitRecovery
            active.snoozedUntil = latest.snoozedUntil
            active.latestRunId = latest.latestRunId
            if active != activeSession { activeSession = active }
        }
        if statusError != nil { statusError = nil }

        if archivedSessions.contains(where: { presentation.activeIDs.contains($0.id) }) {
            archivedSessions.removeAll { presentation.activeIDs.contains($0.id) }
        }
        if nextSessions.count < previousCount {
            await loadArchivedSessions()
        } else if sessionsChanged || projectsChanged {
            persistIndexSnapshot()
        }
        if sessionsChanged || activeSession == nil {
            refreshWorkingTreeStats(for: nextSessions)
        }
    }

    func refreshAllIfAuto() async {
        startShellObservation()
        let autoCheck = UserDefaults.standard.object(forKey: ClaudeFeaturePreference.codeAutoHealthKey) as? Bool ?? true
        guard autoCheck else { return }
        if !sessions.isEmpty, let last = lastSuccessfulRefreshAt, Date().timeIntervalSince(last) < 10 {
            return
        }
        await refreshAll(silent: true)
    }

    private var refreshGeneration = 0
    @ObservationIgnored private var refreshForced = false
    @ObservationIgnored private var refreshForceQueued = false

    func refreshAll(silent: Bool = false) async {
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else {
            stopShellObservation()
            hostStatus = nil
            statusError = "尚未连接 T3"
            return
        }
        startShellObservation()
        let wantsForce = !silent
        if wantsForce { isRefreshing = true }
        if let refreshTask {
            if wantsForce && !refreshForced { refreshForceQueued = true }
            await refreshTask.value
            return
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        refreshForced = wantsForce
        refreshForceQueued = false
        let task = Task {
            await fetchIndex(generation: generation, force: wantsForce)
            if refreshForceQueued, refreshGeneration == generation {
                refreshForceQueued = false
                refreshForced = true
                await fetchIndex(generation: generation, force: true)
            }
        }
        refreshTask = task
        await task.value
        if refreshGeneration == generation {
            refreshTask = nil
            refreshForced = false
            isRefreshing = false
        }
    }

    private func fetchIndex(generation: Int, force: Bool) async {
        var listFailure: String?
        do {
            let list = try await T3CodeBackend.shared.listSessions(engine: "all", force: force)
            guard !Task.isCancelled, refreshGeneration == generation else { return }
            let unavailable = Set(list.unavailableEngines ?? [])
            let receivedIDs = Set(list.sessions.map(\.id))
            restoreLegacyDrafts(knownIDs: receivedIDs)
            let retained = sessions.filter { unavailable.contains($0.engine) && !receivedIDs.contains($0.id) }
            let next = retained.isEmpty ? list.sessions : (list.sessions + retained).sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id < $1.id
            }
            if sessions != next { sessions = next }
            let nextSubagents = list.subagentsByParent ?? [:]
            if subagentsByParent != nextSubagents { subagentsByParent = nextSubagents }
            let autoResume = await T3CodeBackend.shared.currentAutoResumeLimitedThreads()
            let promptSug = await T3CodeBackend.shared.currentPromptSuggestionsEnabled()
            guard !Task.isCancelled, refreshGeneration == generation else { return }
            if autoResumeLimitedThreads != autoResume { autoResumeLimitedThreads = autoResume }
            if promptSuggestionsEnabled != promptSug { promptSuggestionsEnabled = promptSug }
            lastSuccessfulRefreshAt = Date()
            if let projects = list.projects, projects != self.projects { self.projects = projects }
        } catch is CancellationError {
            return
        } catch {
            listFailure = error.localizedDescription
        }
        let hostFailure = await updateHostStatus(generation: generation)
        if listFailure == nil, force {
            let currentProjects = self.projects
            async let archivedTask: [CodeSessionSummary]? = try? await T3CodeBackend.shared.archivedSessions()
            async let modelsTask: Void = loadFavoriteModels()
            async let iconsTask: Void = CodeProjectIconCache.shared.reloadForRefresh(projects: currentProjects)
            let archived = await archivedTask
            _ = await (modelsTask, iconsTask)
            if let archived, self.refreshGeneration == generation, self.archivedSessions != archived {
                self.archivedSessions = archived
            }
        } else if listFailure == nil, archivedSessions.isEmpty {
            Task { [weak self] in
                guard let archived = try? await T3CodeBackend.shared.archivedSessions(),
                      let self, self.refreshGeneration == generation else { return }
                if self.archivedSessions != archived {
                    self.archivedSessions = archived
                    self.persistIndexSnapshot()
                }
            }
        }
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        statusError = listFailure ?? hostFailure
        if let failure = listFailure ?? hostFailure, !linkPhase.isBusy {
            // 状态接口都打不通了，就别再挂着「已连接」的绿点（重连中不改相位，免得抢掉转圈）。
            applyLinkPhase(.failed(failure))
        }
        if listFailure == nil {
            persistIndexSnapshot()
            schedulePreload()
            refreshWorkingTreeStats(for: sessions)
            if !force {
                Task { [weak self] in await self?.loadFavoriteModels() }
            }
        }
    }

    private func updateHostStatus(generation: Int) async -> String? {
        do {
            let (status, route) = try await T3CodeBackend.shared.fetchStatus()
            guard !Task.isCancelled, refreshGeneration == generation else { return nil }
            hostStatus = status
            activeRouteLabel = route
            return nil
        } catch is CancellationError {
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func loadDefaultWorkspaces() async {
        if let cached = defaultWorkspaces, Date().timeIntervalSince(cached.fetchTime) < 60 {
            workspaces = cached.value
            return
        }
        await loadWorkspaces()
    }

    func loadWorkspaces(browse: String? = nil) async {
        #if DEBUG
        if isDebugDemoMode {
            workspaces = CodeWorkspacesResponse(
                recent: [
                    CodeWorkspaceRecent(cwd: "/Users/demo/Projects/TokenBoard-iOS", name: "TokenBoard-iOS", sessionCount: 2, lastUpdatedAt: "2026-11-24T09:28:00Z", gitBranch: "main", exists: true),
                    CodeWorkspaceRecent(cwd: "/Users/demo/Projects/AgentConfig", name: "AgentConfig", sessionCount: 1, lastUpdatedAt: "2026-11-23T15:02:00Z", gitBranch: "master", exists: true),
                ],
                browse: CodeWorkspaceBrowseNode(
                    path: "/Users/demo/Projects",
                    parentPath: "/Users/demo",
                    directories: [
                        CodeDirectoryEntry(name: "TokenBoard-iOS", path: "/Users/demo/Projects/TokenBoard-iOS"),
                        CodeDirectoryEntry(name: "AgentConfig", path: "/Users/demo/Projects/AgentConfig"),
                    ]
                )
            )
            return
        }
        #endif
        workspaceLoadGeneration += 1
        let generation = workspaceLoadGeneration
        isWorkspacesLoading = true
        defer {
            if generation == workspaceLoadGeneration { isWorkspacesLoading = false }
        }
        do {
            let response = try await T3CodeBackend.shared.fetchWorkspaces(browse: browse)
            guard !Task.isCancelled, generation == workspaceLoadGeneration else { return }
            workspaces = response
            if browse == nil { defaultWorkspaces = (Date(), response) }
        } catch {
            guard !Task.isCancelled, generation == workspaceLoadGeneration else { return }
            sessionError = error.localizedDescription
        }
    }

    @ObservationIgnored private var favoriteSyncTask: Task<Void, Never>?
    @ObservationIgnored private var pendingFavorites: [(item: CodeFavoriteModel, enabled: Bool)] = []

    private func applyCatalog(_ value: CodeModelCatalog) {
        if modelCatalog != value { modelCatalog = value }
        if pendingFavorites.isEmpty && favoriteModels != value.favorites { favoriteModels = value.favorites }
    }

    func loadFavoriteModels() async { await loadModels() }

    func activeFavoriteModels(project: String?) -> [CodeFavoriteModel] {
        let ready = Set(readyEngines(project: project).map(\.engine))
        return modelCatalog.visibleFavorites(favoriteModels, ready: ready)
    }

    private func resolvedFavoriteKey(engine: String?, modelID: String?) -> String? {
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let resolvedEngine = engine ?? activeSession?.engine ?? ""
        if let slash = raw.firstIndex(of: "/") {
            let prefix = String(raw[..<slash])
            let rest = String(raw[raw.index(after: slash)...])
            let isKnownEngine = !prefix.isEmpty && (
                prefix == resolvedEngine
                    || hostStatus?.engines.contains(where: { $0.engine == prefix }) == true
                    || favoriteModels.contains(where: { $0.engine == prefix })
            )
            if isKnownEngine, !rest.isEmpty { return "\(prefix)/\(rest)" }
        }
        guard !resolvedEngine.isEmpty else { return nil }
        return "\(resolvedEngine)/\(raw)"
    }

    func isFavoriteModel(engine: String?, model: CodeModelOption) -> Bool {
        let resolvedEngine = model.provider ?? engine ?? activeSession?.engine ?? ""
        guard !resolvedEngine.isEmpty else { return false }
        return favoriteModels.contains { $0.engine == resolvedEngine && $0.modelId == model.id }
    }

    func isFavoriteModel(engine: String?, modelID: String?) -> Bool {
        guard let key = resolvedFavoriteKey(engine: engine, modelID: modelID) else { return false }
        return favoriteModels.contains { $0.id == key }
    }

    func toggleFavoriteModel(engine: String?, model: CodeModelOption) {
        let resolvedEngine = model.provider ?? engine ?? activeSession?.engine ?? ""
        guard !resolvedEngine.isEmpty else { return }
        let driver = hostStatus?.engines.first(where: { $0.engine == resolvedEngine })?.driver
        let item = CodeFavoriteModel(
            engine: resolvedEngine,
            modelId: model.id,
            name: model.displayName,
            driver: driver,
            isFromServer: true
        )
        toggleFavoriteModel(item)
    }

    /// 直接读写 T3 `settings.favorites`：先乐观更新界面，再通过 `server.updateSettings` 写回 T3，失败时回滚并提示原因。
    func toggleFavoriteModel(_ item: CodeFavoriteModel) {
        let previous = favoriteModels
        var next = favoriteModels
        if let existingIndex = next.firstIndex(where: { $0.id == item.id }) {
            next.remove(at: existingIndex)
        } else {
            next.append(item)
        }
        favoriteSyncError = nil
        favoriteModels = next
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else {
            favoriteModels = previous
            favoriteSyncError = "尚未连接 T3，无法同步收藏模型。"
            return
        }
        pendingFavorites.append((item, next.contains { $0.id == item.id }))
        guard favoriteSyncTask == nil else { return }
        let version = configurationVersion
        favoriteSyncTask = Task { [weak self] in
            guard let self, version == self.configurationVersion else { return }
            var confirmed = previous
            while let change = self.pendingFavorites.first {
                do {
                    confirmed = try await T3CodeBackend.shared.setFavorite(change.item, favorite: change.enabled)
                } catch {
                    guard version == self.configurationVersion else { return }
                    self.favoriteSyncError = "收藏同步到 T3 失败：\(error.localizedDescription)"
                }
                guard version == self.configurationVersion else { return }
                self.pendingFavorites.removeFirst()
            }
            self.favoriteModels = confirmed
            self.favoriteSyncTask = nil
            await self.loadModels()
        }
    }

    func loadModels() async {
        #if DEBUG
        if isDebugDemoMode {
            modelCatalog = CodeModelCatalog(models: Self.debugModels, favorites: CodeDemoFixtures.demoFavoriteModels)
            favoriteModels = CodeDemoFixtures.demoFavoriteModels
            return
        }
        #endif
        guard isConfigured, !isModelsLoading else { return }
        let version = configurationVersion
        isModelsLoading = true
        defer { if version == configurationVersion { isModelsLoading = false } }
        if let value = try? await T3CodeBackend.shared.modelCatalog(), version == configurationVersion {
            applyCatalog(value)
        }
    }

    func cachedPreview(for id: String) -> [CodeTimelineItem] {
        if let items = cachedTimelines[id] { return Array(items.suffix(12)) }
        #if DEBUG
        if isDebugDemoMode, !id.hasPrefix("demo-new-") { return Array(CodeDemoFixtures.demoTimeline.suffix(12)) }
        #endif
        return []
    }

    func loadPreview(for id: String) async -> [CodeTimelineItem] {
        let source = diskCache
        let cached = cachedPreview(for: id)
        if !cached.isEmpty { return cached }
        if let disk = await diskCache.loadSession(id: id), !disk.timeline.isEmpty {
            guard source === diskCache else { return [] }
            storeInRAMCache(id: id, items: disk.timeline, hasMore: disk.hasMoreHistory)
            return Array(disk.timeline.suffix(12))
        }
        guard isConfigured else { return [] }
        let items = (try? await T3CodeBackend.shared.fetchPreviewTimeline(id: id)) ?? []
        guard source === diskCache else { return [] }
        if !items.isEmpty {
            storeInRAMCache(id: id, items: items, hasMore: false)
            let known = sessions.first { $0.id == id } ?? archivedSessions.first { $0.id == id }
            persistSessionRecord(id: id, session: known, timeline: items, hasMore: false)
        }
        return Array(items.suffix(12))
    }

    /// 后台预构建时间线分组，并预热尾部可见回复的 Markdown / 路径链接 / 语法高亮缓存。
    nonisolated private static func buildAndPrewarmGroups(
        items: [CodeTimelineItem],
        fileRoot: String?,
        prewarmTailGroups: Int
    ) -> [CodeTimelineGroup] {
        let groups = CodeTimelineGroup.build(from: items)
        if prewarmTailGroups > 0, !groups.isEmpty {
            var texts: [String] = []
            for group in groups.suffix(prewarmTailGroups) where group.isResponse {
                for item in group.items where group.visibleCompletedIDs.contains(item.id) {
                    if !item.text.isEmpty { texts.append(item.text) }
                }
            }
            if !texts.isEmpty {
                ClaudeMarkdownView.prewarm(
                    texts: texts,
                    fileRoot: fileRoot,
                    bodySize: ClaudeChatTypography.bodySize
                )
            }
        }
        return groups
    }

    private func setTimeline(_ items: [CodeTimelineItem], prebuiltGroups: [CodeTimelineGroup]?) {
        if let prebuiltGroups {
            searchHistoryRevision &+= 1
            suppressTimelineGroupRebuild = true
            timeline = items
            suppressTimelineGroupRebuild = false
            timelineGroups = prebuiltGroups
            timelineGroupIndex = CodeTimelineGroupIndex(groups: prebuiltGroups)
        } else {
            timeline = items
        }
    }

    private func storeInRAMCache(
        id: String,
        items: [CodeTimelineItem],
        groups: [CodeTimelineGroup]? = nil,
        hasMore: Bool
    ) {
        guard !items.isEmpty else { return }
        let capped = items.count > 500 ? Array(items.suffix(500)) : items
        cachedTimelines[id] = capped
        if let groups, items.count <= 500 {
            cachedTimelineGroups[id] = groups
        } else {
            cachedTimelineGroups[id] = nil
        }
        cachedHasMoreHistory[id] = hasMore || items.count > capped.count
        cachedTimelineOrder.removeAll { $0 == id }
        cachedTimelineOrder.append(id)
        while cachedTimelineOrder.count > 30 {
            let evicted = cachedTimelineOrder.removeFirst()
            cachedTimelines[evicted] = nil
            cachedTimelineGroups[evicted] = nil
            cachedHasMoreHistory[evicted] = nil
        }
    }

    private func persistIndexSnapshot() {
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else { return }
        let snapshot = CodeCachedIndexSnapshot(
            sessions: sessions,
            projects: projects,
            archivedSessions: archivedSessions,
            scheduledTasks: [],
            hostStatus: hostStatus,
            savedAt: Date()
        )
        Task.detached(priority: .utility) { [diskCache] in
            await diskCache.saveIndex(snapshot)
        }
    }

    private func persistSessionRecord(
        id: String,
        session: CodeSessionSummary?,
        timeline: [CodeTimelineItem],
        hasMore: Bool
    ) {
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard !timeline.isEmpty else { return }
        let record = CodeCachedSessionRecord(
            sessionId: id,
            updatedAt: session?.updatedAt ?? "",
            session: session,
            timeline: timeline,
            hasMoreHistory: hasMore,
            savedAt: Date()
        )
        Task.detached(priority: .utility) { [diskCache] in
            guard T3Settings.isConfigured else { return }
            await diskCache.saveSession(record)
        }
    }

    private func cancelPreload() {
        preloadTask?.cancel()
        preloadTask = nil
    }

    private func canApplyPreload(from source: CodeDiskCache, configuration version: Int) -> Bool {
        !Task.isCancelled && source === diskCache && configurationVersion == version
            && isForeground && activeSession == nil && isConfigured
    }

    private func schedulePreload() {
        guard isForeground, activeSession == nil else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        cancelPreload()
        let source = diskCache
        let version = configurationVersion
        preloadTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled, let candidates = self?.prioritizedPreloadCandidates() else { return }
            for (index, session) in candidates.enumerated() {
                guard let self, self.canApplyPreload(from: source, configuration: version) else { return }
                let prewarmTail = index < 6 ? 6 : 0
                let freshOnDisk = await source.isSessionFresh(id: session.id, updatedAt: session.updatedAt)
                guard self.canApplyPreload(from: source, configuration: version) else { return }
                if freshOnDisk {
                    if self.cachedTimelines[session.id] != nil && self.cachedTimelineGroups[session.id] != nil { continue }
                    let disk = await source.loadSession(id: session.id)
                    guard self.canApplyPreload(from: source, configuration: version) else { return }
                    if let disk, !disk.timeline.isEmpty, disk.updatedAt >= session.updatedAt {
                        let capped = disk.timeline.count > 500 ? Array(disk.timeline.suffix(500)) : disk.timeline
                        let fileRoot = session.cwd
                        let groups = await Task.detached(priority: .utility) {
                            Self.buildAndPrewarmGroups(items: capped, fileRoot: fileRoot, prewarmTailGroups: prewarmTail)
                        }.value
                        guard self.canApplyPreload(from: source, configuration: version) else { return }
                        self.storeInRAMCache(id: session.id, items: capped, groups: groups, hasMore: disk.hasMoreHistory)
                        continue
                    }
                    // A manifest hit is not a decoded hit. Recover via the
                    // same lightweight remote preview if the file cannot load.
                }

                guard let items = try? await T3CodeBackend.shared.fetchPreviewTimeline(id: session.id),
                      self.canApplyPreload(from: source, configuration: version) else {
                    continue
                }
                if !items.isEmpty {
                    let capped = items.count > 500 ? Array(items.suffix(500)) : items
                    let fileRoot = session.cwd
                    let groups = await Task.detached(priority: .utility) {
                        Self.buildAndPrewarmGroups(items: capped, fileRoot: fileRoot, prewarmTailGroups: prewarmTail)
                    }.value
                    guard self.canApplyPreload(from: source, configuration: version) else { return }
                    self.storeInRAMCache(id: session.id, items: capped, groups: groups, hasMore: false)
                    self.persistSessionRecord(id: session.id, session: session, timeline: items, hasMore: false)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
    }

    private func prioritizedPreloadCandidates() -> [CodeSessionSummary] {
        var result: [CodeSessionSummary] = []
        var seen = Set<String>()
        for session in sessions where session.archived != true && (session.pinnedAt != nil || session.running || session.awaitingApproval) {
            if seen.insert(session.id).inserted { result.append(session) }
        }
        for session in sessions where session.archived != true {
            if seen.insert(session.id).inserted { result.append(session) }
            if result.count >= 12 { break }
        }
        return Array(result.prefix(12))
    }

    func renameSession(id: String, title input: String) async throws {
        let title = String(input.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(80))
        guard !title.isEmpty else { return }
        #if DEBUG
        if !isDebugDemoMode {
            try await T3CodeBackend.shared.updateConfig(sessionId: id, title: title)
        }
        #else
        try await T3CodeBackend.shared.updateConfig(sessionId: id, title: title)
        #endif
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].title = title }
        if activeSession?.id == id { activeSession?.title = title }
        persistIndexSnapshot()
    }

    func organizeSession(id: String, action: String, snoozedUntil: Date? = nil) async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        try await T3CodeBackend.shared.organizeThread(
            id: id,
            action: action,
            snoozedUntil: snoozedUntil.map { formatter.string(from: $0) }
        )
        await refreshAll()
    }

    func organizeSession(id: String, action: String, snoozedUntilISO: String) async throws {
        try await T3CodeBackend.shared.organizeThread(
            id: id,
            action: action,
            snoozedUntil: snoozedUntilISO
        )
        await refreshAll()
    }

    func regenerateSessionTitle(id: String) async throws {
        regeneratingTitleSessionIDs.insert(id)
        defer { regeneratingTitleSessionIDs.remove(id) }
        try await T3CodeBackend.shared.regenerateTitle(sessionId: id)
        await refreshAll()
    }

    // MARK: - VCS / Git Controls (T3 Parity)

    func refreshActiveVcsStatus(localOnly: Bool = false) async {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else {
            activeVcsStatus = nil
            return
        }
        isVcsStatusLoading = true
        defer { isVcsStatusLoading = false }
        do {
            let status = try await T3CodeBackend.shared.fetchVcsStatus(cwd: cwd, localOnly: localOnly)
            guard activeSession?.cwd == cwd else { return }
            activeVcsStatus = status
            if let branch = status.refName, !branch.isEmpty {
                activeSession?.gitBranch = branch
                if let sid = activeSession?.id, let idx = sessions.firstIndex(where: { $0.id == sid }) {
                    sessions[idx].gitBranch = branch
                }
            }
            workingTreeStats[cwd] = CodeTreeStats(added: status.insertions, removed: status.deletions)
        } catch {
            // Keep prior status on transient refresh error
        }
    }

    private func withGitActionProgress<T>(
        _ initialLabel: String,
        actionName: String,
        _ work: () async throws -> T
    ) async throws -> T {
        isRunningGitAction = true
        gitActionProgress = initialLabel
        #if canImport(UIKit)
        let bgTask = GitBackgroundTaskToken(name: "tokenboard.git.\(actionName)")
        #endif
        defer {
            #if canImport(UIKit)
            bgTask.end()
            #endif
            isRunningGitAction = false
            gitActionProgress = nil
        }
        return try await work()
    }

    func runGitAction(_ action: T3GitStackedAction, commitMessage: String? = nil) async throws -> T3GitActionOutcome {
        guard let session = activeSession, !session.cwd.isEmpty else {
            throw T3CodeError.invalidResponse
        }
        return try await withGitActionProgress("正在\(action.displayName)…", actionName: action.rawValue) {
            let outcome = try await T3CodeBackend.shared.runGitStackedAction(
                cwd: session.cwd,
                action: action,
                commitMessage: commitMessage,
                expectedBranch: activeVcsStatus?.refName ?? session.gitBranch,
                threadId: session.id,
                projectId: session.projectId,
                onProgress: { [weak self] label in
                    Task { @MainActor in
                        self?.gitActionProgress = label
                    }
                }
            )
            await refreshActiveVcsStatus(localOnly: false)
            return outcome
        }
    }

    func listGitRefs(query: String? = nil, refresh: Bool = false) async throws -> [T3VcsRef] {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else { return [] }
        return try await T3CodeBackend.shared.listVcsRefs(cwd: cwd, query: query, refresh: refresh)
    }

    func switchGitRef(_ refName: String) async throws {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else { throw T3CodeError.invalidResponse }
        try await withGitActionProgress("正在切换到 \(refName)…", actionName: "switch_ref") {
            try await T3CodeBackend.shared.switchVcsRef(cwd: cwd, refName: refName)
            await refreshActiveVcsStatus(localOnly: false)
        }
    }

    func createGitRef(_ refName: String) async throws {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else { throw T3CodeError.invalidResponse }
        try await withGitActionProgress("正在创建分支 \(refName)…", actionName: "create_ref") {
            try await T3CodeBackend.shared.createVcsRef(cwd: cwd, refName: refName, switchRef: true)
            await refreshActiveVcsStatus(localOnly: false)
        }
    }

    func createGitWorktree(baseRef: String, newBranch: String?) async throws -> String {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else { throw T3CodeError.invalidResponse }
        return try await withGitActionProgress("正在创建工作树…", actionName: "create_worktree") {
            let path = try await T3CodeBackend.shared.createVcsWorktree(cwd: cwd, refName: baseRef, newRefName: newBranch)
            await refreshActiveVcsStatus(localOnly: false)
            return path
        }
    }

    func pullGit() async throws {
        guard let cwd = activeSession?.cwd, !cwd.isEmpty else { throw T3CodeError.invalidResponse }
        try await withGitActionProgress("正在拉取远程更新…", actionName: "pull") {
            try await T3CodeBackend.shared.pullVcs(cwd: cwd)
            await refreshActiveVcsStatus(localOnly: false)
        }
    }

    func linkPullRequest(reference: String) async throws -> T3VcsPullRequest {
        guard let session = activeSession, !session.cwd.isEmpty else { throw T3CodeError.invalidResponse }
        return try await withGitActionProgress("正在关联 PR…", actionName: "link_pr") {
            let pr = try await T3CodeBackend.shared.resolveAndLinkPullRequest(
                cwd: session.cwd,
                threadId: session.id,
                reference: reference
            )
            await refreshActiveVcsStatus(localOnly: false)
            return pr
        }
    }

    func organizeSessions(ids: [String], action: CodeBulkTriage) async throws -> CodeBulkTriageResult {
        let version = configurationVersion
        let host = Self.currentHost
        let result = try await T3CodeBackend.shared.organizeThreads(ids: ids, action: action, expectedHost: host)
        guard version == configurationVersion, host == Self.currentHost else { throw CancellationError() }
        if result.confirmed > 0 { await syncFromShellCache() }
        return result
    }

    /// 让 T3 搜对话内容；至少两个字才搜。
    func searchSessions(_ query: String) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, isConfigured else {
            searchMatches = []
            return
        }
        isSearchingThreads = true
        defer { isSearchingThreads = false }
        do {
            searchMatches = try await T3CodeBackend.shared.searchThreads(query: trimmed)
        } catch {
            searchMatches = []
        }
    }

    func manageSession(id: String, action: String) async throws {
        #if DEBUG
        if !isDebugDemoMode {
            try await T3CodeBackend.shared.manageSession(id: id, action: action)
        }
        #else
        try await T3CodeBackend.shared.manageSession(id: id, action: action)
        #endif
        if action == "trash" {
            sessions.removeAll { $0.id == id }
            archivedSessions.removeAll { $0.id == id }
            cachedTimelines[id] = nil
            cachedTimelineGroups[id] = nil
            cachedHasMoreHistory[id] = nil
            cachedTimelineOrder.removeAll { $0 == id }
            clearDraft(for: id)
            Task.detached(priority: .utility) { [diskCache] in
                await diskCache.removeSession(id: id)
            }
        } else if action == "archive" {
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                var item = sessions[i]
                item.archived = true
                sessions[i] = item
                if !archivedSessions.contains(where: { $0.id == id }) {
                    archivedSessions.insert(item, at: 0)
                }
            }
            #if DEBUG
            if !isDebugDemoMode {
                await loadArchivedSessions()
            }
            #else
            await loadArchivedSessions()
            #endif
        } else if action == "restore" || action == "unarchive" {
            archivedSessions.removeAll { $0.id == id }
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                sessions[i].archived = false
            }
            #if DEBUG
            if !isDebugDemoMode {
                await refreshAll(silent: true)
            }
            #else
            await refreshAll(silent: true)
            #endif
        }
        persistIndexSnapshot()
    }

    /// 进页前同步命中内存缓存，避免等待网络往返导致首帧白屏。
    @discardableResult
    func prepareSessionCache(_ id: String) -> Bool {
        #if DEBUG
        if isDebugDemoMode { return true }
        #endif
        if activeSession?.id == id, !timeline.isEmpty { return true }
        guard let ram = cachedTimelines[id], !ram.isEmpty else { return false }
        let knownSession = sessionSummary(for: id)
        isLoadingOlderHistory = false
        pendingApprovals = []
        queuedRuns = []
        currentDiff = nil
        streamingAssistantID = nil
        activeSession = knownSession
        setTimeline(ram, prebuiltGroups: cachedTimelineGroups[id])
        if cachedTimelineGroups[id] == nil {
            cachedTimelineGroups[id] = timelineGroups
        }
        hasMoreHistory = cachedHasMoreHistory[id] ?? false
        isSessionLoading = false
        return true
    }

    func openSession(_ id: String, beforeCommit: (@MainActor () async -> Void)? = nil) async {
        #if DEBUG
        if isDebugDemoMode, let demo = sessions.first(where: { $0.id == id }) {
            activeSession = demo
            timeline = id.hasPrefix("demo-new-") ? [] : CodeDemoFixtures.demoTimeline
            pendingApprovals = id == "demo-pi-code-1" ? [CodeDemoFixtures.demoApproval] : []
            availableCommands = CodeDemoFixtures.demoCommands
            modelCatalog = CodeModelCatalog(models: Self.debugModels, favorites: CodeDemoFixtures.demoFavoriteModels)
            gitSummary = CodeGitSummary(isGitRepo: true, branch: demo.gitBranch, added: demo.gitAdded, removed: demo.gitRemoved, changedFiles: 3)
            sessionError = nil
            return
        }
        #endif

        cancelPreload()
        sessionLoadGeneration += 1
        let gen = sessionLoadGeneration
        stopEventStream()
        resourcesTask?.cancel()
        resourcesTask = nil
        sessionError = nil
        await T3CodeBackend.shared.focusThread(id)
        guard sessionLoadGeneration == gen, !Task.isCancelled else { return }
        if preparedSessionID == id, activeSession?.id == id {
            preparedSessionID = nil
            startEventStream(for: id)
            loadSessionResources(for: id, generation: gen)
            return
        }
        preparedSessionID = nil
        // 远端订阅与本地读盘、排版并行。仍由同一个加载任务按缓存、最新快照的顺序提交。
        async let remoteDetail = T3CodeBackend.shared.getSessionDetail(id: id, withResources: false)
        if activeSession?.id != id {
            let knownSession = sessionSummary(for: id)
            if let ram = cachedTimelines[id], !ram.isEmpty {
                setTimeline(ram, prebuiltGroups: cachedTimelineGroups[id])
                if cachedTimelineGroups[id] == nil {
                    cachedTimelineGroups[id] = timelineGroups
                }
                hasMoreHistory = cachedHasMoreHistory[id] ?? false
                isSessionLoading = false
            } else {
                setTimeline([], prebuiltGroups: [])
                hasMoreHistory = false
                isSessionLoading = true
            }
            isLoadingOlderHistory = false
            pendingApprovals = []
            queuedRuns = []
            currentDiff = nil
            availableCommands = []
            availableRuntimeModes = []
            availableInteractionModes = []
            streamingAssistantID = nil
            activeSession = knownSession

            if timeline.isEmpty, let disk = await diskCache.loadSession(id: id) {
                guard !Task.isCancelled, sessionLoadGeneration == gen else { return }
                if !disk.timeline.isEmpty {
                    let fileRoot = knownSession?.cwd ?? disk.session?.cwd
                    let diskItems = disk.timeline
                    let groups = await Task.detached(priority: .userInitiated) {
                        Self.buildAndPrewarmGroups(items: diskItems, fileRoot: fileRoot, prewarmTailGroups: 8)
                    }.value
                    await beforeCommit?()
                    guard !Task.isCancelled, sessionLoadGeneration == gen else { return }
                    setTimeline(diskItems, prebuiltGroups: groups)
                    hasMoreHistory = disk.hasMoreHistory
                    storeInRAMCache(id: id, items: diskItems, groups: groups, hasMore: disk.hasMoreHistory)
                    if activeSession == nil { activeSession = disk.session }
                    isSessionLoading = false
                }
            }
        } else if timeline.isEmpty {
            isSessionLoading = true
        }
        do {
            let (detail, route) = try await remoteDetail
            guard !Task.isCancelled, sessionLoadGeneration == gen else { return }
            let retainsCachedHistory = detail.hasMoreHistory == true
                && !detail.timeline.isEmpty
                && timeline.count > detail.timeline.count
                && Array(timeline.suffix(detail.timeline.count)) == detail.timeline
            let effectiveTimeline = retainsCachedHistory ? timeline : detail.timeline
            let effectiveHasMore = retainsCachedHistory ? hasMoreHistory : (detail.hasMoreHistory ?? false)
            let prebuiltGroups: [CodeTimelineGroup]? = if !retainsCachedHistory, timeline != detail.timeline {
                await Task.detached(priority: .userInitiated) {
                    Self.buildAndPrewarmGroups(
                        items: detail.timeline,
                        fileRoot: detail.session.cwd,
                        prewarmTailGroups: 8
                    )
                }.value
            } else {
                nil
            }
            await beforeCommit?()
            guard !Task.isCancelled, sessionLoadGeneration == gen else { return }
            activeRouteLabel = route
            applyDetail(detail, prebuiltGroups: prebuiltGroups, retainTimeline: retainsCachedHistory)
            storeInRAMCache(
                id: id,
                items: effectiveTimeline,
                groups: prebuiltGroups ?? timelineGroups,
                hasMore: effectiveHasMore
            )
            persistSessionRecord(
                id: id,
                session: detail.session,
                timeline: effectiveTimeline,
                hasMore: effectiveHasMore
            )
            activeSession?.unread = false
            if let i = sessions.firstIndex(where: { $0.id == id }) {
                sessions[i].unread = false
            }
            Task { try? await T3CodeBackend.shared.visitThread(id: id) }
            isSessionLoading = false
            startEventStream(for: id)
            loadSessionResources(for: id, generation: gen)
        } catch {
            guard sessionLoadGeneration == gen else { return }
            isSessionLoading = false
            if !Task.isCancelled {
                sessionError = timeline.isEmpty
                    ? error.localizedDescription
                    : "当前离线，正在展示本地缓存"
            }
        }
    }

    private func loadSessionResources(for id: String, generation: Int) {
        guard activeSession?.readOnly != true else { return }
        resourcesTask = Task { [weak self] in
            guard let res = try? await T3CodeBackend.shared.fetchSessionResources(id: id),
                  !Task.isCancelled,
                  let self,
                  self.sessionLoadGeneration == generation,
                  self.activeSession?.id == id else { return }
            if !res.commands.isEmpty { self.availableCommands = res.commands }
            self.availableRuntimeModes = res.runtimeModes
            self.availableInteractionModes = res.interactionModes
            await self.loadModels()
        }
    }

    func leaveSession() {
        flushPendingDeltas()
        if let id = activeSession?.id {
            commitDraft(for: id)
            if timeline.count > 500 {
                let snapshot = timeline
                let version = configurationVersion
                let generation = sessionLoadGeneration + 1
                cachedTimelines[id] = nil
                cachedTimelineGroups[id] = nil
                let history = hasMoreHistory
                let preparation = Task.detached(priority: .utility) {
                    let tail = Array(snapshot.suffix(500))
                    return (tail, CodeTimelineGroup.build(from: tail))
                }
                Task { [weak self] in
                    let (tail, groups) = await preparation.value
                    guard let self, self.configurationVersion == version, self.activeSession?.id != id,
                          self.sessionLoadGeneration == generation else { return }
                    self.storeInRAMCache(id: id, items: tail, groups: groups, hasMore: true)
                }
                persistSessionRecord(id: id, session: activeSession, timeline: snapshot, hasMore: history)
            } else if !timeline.isEmpty {
                storeInRAMCache(
                    id: id,
                    items: timeline,
                    groups: timelineGroups,
                    hasMore: hasMoreHistory
                )
                persistSessionRecord(id: id, session: activeSession, timeline: timeline, hasMore: hasMoreHistory)
            }
        }
        sessionLoadGeneration += 1
        isSessionLoading = false
        hasMoreHistory = false
        isLoadingOlderHistory = false
        stopEventStream()
        stopPromptSuggestionObservation()
        canRollbackActiveSession = false
        resourcesTask?.cancel()
        resourcesTask = nil
        activeSession = nil
        let leavingGeneration = sessionLoadGeneration
        Task { [weak self] in
            guard self?.sessionLoadGeneration == leavingGeneration, self?.activeSession == nil else { return }
            await T3CodeBackend.shared.focusThread(nil)
        }
        latestSeq = 0
        setTimeline([], prebuiltGroups: [])
        pendingApprovals = []
        queuedRuns = []
        currentDiff = nil
        sessionError = nil
        streamingAssistantID = nil
        if hasPendingShellSync {
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(150))
                guard let self, self.activeSession == nil, self.hasPendingShellSync else { return }
                await self.syncFromShellCache()
            }
        }
        schedulePreload()
    }

    func loadOlderHistory() async {
        guard let sid = activeSession?.id, hasMoreHistory, !isLoadingOlderHistory else { return }
        #if DEBUG
        if isDebugDemoMode {
            hasMoreHistory = false
            return
        }
        #endif
        let generation = sessionLoadGeneration
        let syncGeneration = timelineSyncGeneration
        let source = diskCache
        isLoadingOlderHistory = true
        defer {
            if sessionLoadGeneration == generation { isLoadingOlderHistory = false }
        }
        do {
            let host = Self.currentHost
            let page = try await T3CodeBackend.shared.loadOlderHistory(
                sessionId: sid, oldestVisibleID: timeline.first?.id, expectedHost: host
            )
            var attempts = 0
            while true {
                guard source === diskCache, activeSession?.id == sid, Self.currentHost == host,
                      sessionLoadGeneration == generation, timelineSyncGeneration == syncGeneration,
                      !Task.isCancelled else { return }
                flushPendingDeltas()
                let revision = timelineRevision
                let snapshot = timeline
                let head = timelineGroups.first
                let work = Task.detached(priority: .userInitiated) {
                    T3PreparedHistory(page: page.items, current: snapshot, head: head)
                }
                let prepared = await withTaskCancellationHandler(operation: {
                    await work.value
                }, onCancel: { work.cancel() })
                guard source === diskCache, activeSession?.id == sid, Self.currentHost == host,
                      sessionLoadGeneration == generation, timelineSyncGeneration == syncGeneration,
                      !Task.isCancelled else { return }
                flushPendingDeltas()
                switch prepared.apply(current: timeline, groups: timelineGroups,
                                      index: timelineGroupIndex, revisionUnchanged: revision == timelineRevision) {
                case .ready(let items, let groups):
                    setTimeline(items, prebuiltGroups: groups)
                case .unchanged:
                    break
                case .needsPreparation:
                    // A very unusual overlap may keep moving during a live turn. Wait
                    // briefly and retry against the actual head, then settle directly.
                    attempts += 1
                    if attempts >= 4 {
                        let settled = T3PreparedHistory(page: page.items, current: timeline, head: timelineGroups.first)
                        if case .ready(let items, let groups) = settled.apply(
                            current: timeline, groups: timelineGroups, index: timelineGroupIndex, revisionUnchanged: true
                        ) {
                            setTimeline(items, prebuiltGroups: groups)
                        }
                        break
                    }
                    try await Task.sleep(for: .milliseconds(min(400, attempts * 80)))
                    continue
                }
                break
            }
            hasMoreHistory = page.hasMore
            storeInRAMCache(id: sid, items: timeline, groups: timelineGroups, hasMore: page.hasMore)
            persistSessionRecord(id: sid, session: activeSession, timeline: timeline, hasMore: page.hasMore)
        } catch T3CodeError.disconnected {
            // An in-flight history request can become stale during a route handover.
        } catch is CancellationError {
            // Leaving a Code conversation isn't a load error.
        } catch {
            if activeSession?.id == sid, sessionLoadGeneration == generation {
                sessionError = error.localizedDescription
            }
        }
    }

    func createSession(
        cwd: String,
        engine: String = "pi",
        model: String? = nil,
        thinkingLevel: String? = nil,
        title: String? = nil,
        modelOptions: [String: CodeJSONValue]? = nil,
        interactionMode: String? = nil
    ) async -> String? {
        #if DEBUG
        if isDebugDemoMode {
            let id = "demo-new-\(Int.random(in: 100...999))"
            let created = CodeSessionSummary(
                id: id,
                engine: engine,
                cwd: cwd,
                projectName: URL(fileURLWithPath: cwd).lastPathComponent,
                title: (title?.isEmpty == false ? title! : "新建编程会话"),
                createdAt: "2026-11-24T09:30:00Z",
                updatedAt: "2026-11-24T09:30:00Z",
                messageCount: 0,
                model: model,
                thinkingLevel: thinkingLevel,
                modelOptions: modelOptions?.isEmpty == false ? modelOptions : nil,
                running: false,
                awaitingApproval: false,
                activeClients: 1,
                clientKinds: ["ios"],
                gitBranch: "main",
                gitAdded: 0,
                gitRemoved: 0,
                sessionPath: nil,
                preview: "",
                interactionMode: interactionMode
            )
            sessions.insert(created, at: 0)
            activeSession = created
            timeline = []
            pendingApprovals = []
            availableCommands = CodeDemoFixtures.demoCommands
            modelCatalog = CodeModelCatalog(models: Self.debugModels, favorites: CodeDemoFixtures.demoFavoriteModels)
            return id
        }
        #endif

        do {
            let detail = try await T3CodeBackend.shared.createSession(
                cwd: cwd,
                engine: engine,
                model: model,
                thinkingLevel: thinkingLevel,
                title: title,
                modelOptions: modelOptions,
                interactionMode: interactionMode
            )
            applyDetail(detail)
            sessions.removeAll { $0.id == detail.session.id }
            sessions.insert(detail.session, at: 0)
            preparedSessionID = detail.session.id
            return detail.session.id
        } catch {
            sessionError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func sendMessage(
        _ rawText: String,
        mode: String? = nil,
        attachments: [CodeAttachmentUpload] = [],
        fileQuotes: [CodeFileQuote] = []
    ) async -> Bool {
        guard let session = activeSession else { return false }
        return await sendMessage(
            rawText,
            sessionID: session.id,
            mode: mode ?? (session.running ? "steer" : "prompt"),
            attachments: attachments,
            fileQuotes: fileQuotes
        )
    }

    @discardableResult
    private func sendMessage(
        _ rawText: String,
        sessionID sid: String,
        mode: String,
        attachments: [CodeAttachmentUpload] = [],
        fileQuotes: [CodeFileQuote] = [],
        errorPrefix: String = ""
    ) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty || !fileQuotes.isEmpty else { return false }
        if activeSession?.id == sid { sessionError = nil }

        #if DEBUG
        if isDebugDemoMode {
            guard activeSession?.id == sid else { return false }
            let mapped = attachments.map { CodeTimelineAttachment(kind: $0.kind, name: $0.name, mimeType: $0.mimeType) }
            appendTimelineItem(
                CodeTimelineItem(
                    id: "local-demo-\(UUID().uuidString)",
                    role: "user",
                    text: ([text].filter { !$0.isEmpty } + fileQuotes.map { "文件摘录：" + $0.label }).joined(separator: "\n\n"),
                    thinking: "",
                    model: nil,
                    durationMs: nil,
                    tokensBefore: nil,
                    sourceClient: "ios",
                    timestamp: ISO8601DateFormatter().string(from: Date()),
                    toolCall: nil,
                    attachments: mapped.isEmpty ? nil : mapped
                )
            )
            return true
        }
        #endif

        let source = diskCache
        let entry = CodePendingSubmission(sessionID: sid, text: text, mode: mode, attachments: attachments, fileQuotes: fileQuotes)
        let mustWait = pendingSubmissions.contains { pending in
            pending.sessionID == sid && (pending.status == .waitingForConnection || pending.status.isBusy)
        }
        pendingSubmissions.append(entry)
        if mustWait || !linkPhase.isConnected {
            _ = persistPendingSubmissions()
            schedulePendingFlush()
            return true
        }
        switch await deliverPendingSubmission(entry.id, source: source, host: Self.currentHost) {
        case .sent, .gone:
            return true
        case .waiting:
            schedulePendingFlush(after: .milliseconds(700))
            return true
        case .rejected(let reason):
            guard source === diskCache else { return true }
            removePendingSubmission(entry.id, discardMedia: false)
            if activeSession?.id == sid { sessionError = errorPrefix + reason }
            return false
        }
    }

    func abortActiveTurn() async {
        guard let sid = activeSession?.id else { return }
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.running = false
            return
        }
        #endif
        do {
            try await T3CodeBackend.shared.abort(sessionId: sid)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func forceStopActiveTurn() async {
        guard let sid = activeSession?.id else { return }
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.running = false
            return
        }
        #endif
        do {
            try await T3CodeBackend.shared.forceStop(sessionId: sid)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func resolveApproval(
        _ req: CodeApprovalRequest,
        confirmed: Bool? = nil,
        value: String? = nil,
        cancelled: Bool = false,
        feedback: String? = nil,
        elicitationContent: [String: CodeJSONValue]? = nil
    ) async {
        guard !isSubmittingApproval,
              let session = activeSession, session.id == req.sessionId, session.readOnly != true,
              pendingApprovals.contains(where: { $0.id == req.id && $0.sessionId == req.sessionId })
        else { return }
        isSubmittingApproval = true
        defer { isSubmittingApproval = false }
        sessionError = nil

        var usesGateway = true
        #if DEBUG
        usesGateway = !isDebugDemoMode
        #endif

        do {
            if usesGateway {
                try await T3CodeBackend.shared.respondApproval(
                    sessionId: req.sessionId,
                    request: req,
                    feedback: feedback,
                    confirmed: confirmed,
                    value: value,
                    cancelled: cancelled,
                    elicitationContent: elicitationContent
                )
            }
        } catch {
            if activeSession?.id == req.sessionId { sessionError = error.localizedDescription }
            return
        }
        if activeSession?.id == req.sessionId {
            pendingApprovals.removeAll { $0.id == req.id }
            activeSession?.awaitingApproval = !pendingApprovals.isEmpty
        }
    }

    func updateConfig(
        model: String? = nil,
        thinkingLevel: String? = nil,
        modelOptions: [String: CodeJSONValue]? = nil,
        title: String? = nil
    ) async {
        guard let sid = activeSession?.id else { return }
        let normalizedThinking: String? = thinkingLevel.flatMap { $0.isEmpty ? nil : $0 }
        let switchedEngine: CodeEngineStatus? = {
            guard let model, let slash = model.firstIndex(of: "/") else { return nil }
            let prefix = String(model[..<slash])
            guard !prefix.isEmpty, prefix != activeSession?.engine else { return nil }
            return hostStatus?.engines.first(where: { $0.engine == prefix })
        }()
        #if DEBUG
        if isDebugDemoMode {
            if let switchedEngine {
                activeSession?.engine = switchedEngine.engine
                activeSession?.engineLabel = switchedEngine.label
                activeSession?.engineDriver = switchedEngine.driver
            }
            if let model { activeSession?.model = model }
            if thinkingLevel != nil { activeSession?.thinkingLevel = normalizedThinking }
            if let modelOptions {
                var merged = activeSession?.modelOptions ?? [:]
                for (key, value) in modelOptions {
                    if value == .null { merged.removeValue(forKey: key) } else { merged[key] = value }
                }
                activeSession?.modelOptions = merged.isEmpty ? nil : merged
            }
            if let title { activeSession?.title = title }
            return
        }
        #endif
        let generation = sessionLoadGeneration
        let version = configurationVersion
        let revision = serverConfigurationRevision
        do {
            let confirmed = try await T3CodeBackend.shared.updateConfig(
                sessionId: sid, model: model, thinkingLevel: thinkingLevel,
                modelOptions: modelOptions, title: title
            )
            guard activeSession?.id == sid, sessionLoadGeneration == generation,
                  configurationVersion == version, serverConfigurationRevision == revision else { return }
            applyThreadConfiguration(confirmed, hasModel: confirmed.instanceID != nil)
        } catch {
            if activeSession?.id == sid, sessionLoadGeneration == generation, configurationVersion == version {
                sessionError = error.localizedDescription
            }
        }
    }

    private func applyThreadConfiguration(
        _ value: CodeAppliedThreadConfiguration, hasModel: Bool,
        runtimeMode: String? = nil, interactionMode: String? = nil
    ) {
        guard let current = activeSession else { return }
        var next = current
        if let title = value.title, !title.isEmpty { next.title = title }
        if hasModel {
            next.model = value.model
            next.thinkingLevel = value.thinkingLevel
            next.modelOptions = value.modelOptions
        }
        if let engine = value.instanceID, !engine.isEmpty, next.engine != engine {
            let record = hostStatus?.engines.first { $0.engine == engine }
            next.engine = engine
            next.engineLabel = record?.label
            next.engineDriver = record?.driver
        }
        if let runtimeMode { next.runtimeMode = runtimeMode }
        if let interactionMode { next.interactionMode = interactionMode }
        if next != current {
            activeSession = next
            if let index = sessions.firstIndex(where: { $0.id == current.id }) {
                var row = sessions[index]
                row.title = next.title
                row.engine = next.engine
                row.engineLabel = next.engineLabel
                row.engineDriver = next.engineDriver
                row.model = next.model
                row.thinkingLevel = next.thinkingLevel
                row.modelOptions = next.modelOptions
                row.runtimeMode = next.runtimeMode
                row.interactionMode = next.interactionMode
                if row != sessions[index] { sessions[index] = row }
            }
        }
        if next.engine != current.engine {
            loadSessionResources(for: next.id, generation: sessionLoadGeneration)
        }
    }

    // MARK: - 分叉与合并

    /// 分叉出来的会话记得住原会话，才能提供「合并回原会话」。
    var forkParentId: String? { activeSession?.forkParentId }

    @discardableResult
    func forkCurrentSession() async -> Bool {
        guard let id = activeSession?.id else { return false }
        do {
            guard let newId = try await T3CodeBackend.shared.forkThread(sessionId: id) else {
                sessionError = "服务端没有返回新会话。"
                return false
            }
            await refreshAll(silent: true)
            await openSession(newId)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func mergeBackCurrentSession() async -> Bool {
        guard let id = activeSession?.id, let parent = forkParentId else { return false }
        do {
            try await T3CodeBackend.shared.mergeBackThread(sessionId: id, targetId: parent)
            await refreshAll(silent: true)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    func loadArchivedSessions() async {
        do {
            let version = configurationVersion
            let list = try await T3CodeBackend.shared.archivedSessions()
            guard version == configurationVersion else { return }
            archivedSessions = list
            persistIndexSnapshot()
        } catch {
            if archivedSessions.isEmpty {
                sessionError = error.localizedDescription
            }
        }
    }

    // MARK: - 定时任务

    /// Repeated shell updates reprioritize pending work without interrupting in-flight Git reads.
    func refreshWorkingTreeStats(for sessions: [CodeSessionSummary]) {
        guard T3Settings.isConfigured else { return }
        workingTreeRefresh.offer(sessions.map(\.cwd))
        startWorkingTreeRefreshIfNeeded()
    }

    private func startWorkingTreeRefreshIfNeeded() {
        guard workingTreeStatsTask == nil, workingTreeRefresh.hasPending else { return }
        let version = configurationVersion
        let host = Self.currentHost
        workingTreeStatsTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.configurationVersion == version { self.workingTreeStatsTask = nil }
            }
            guard !Task.isCancelled, self.configurationVersion == version, Self.currentHost == host else { return }
            await withTaskGroup(of: (String, CodeTreeStats?).self) { group in
                func enqueue(_ paths: [String]) {
                    for cwd in paths {
                        group.addTask {
                            let stats = try? await T3CodeBackend.shared.workingTreeStats(cwd: cwd, expectedHost: host)
                            return (cwd, stats.map { CodeTreeStats(added: $0.added, removed: $0.removed) })
                        }
                    }
                }
                enqueue(self.workingTreeRefresh.takeAvailable())
                while let (cwd, stats) = await group.next() {
                    guard !Task.isCancelled, self.configurationVersion == version, Self.currentHost == host else {
                        group.cancelAll()
                        return
                    }
                    self.workingTreeRefresh.finish(cwd, successful: stats != nil)
                    if let stats, self.workingTreeStats[cwd] != stats { self.workingTreeStats[cwd] = stats }
                    enqueue(self.workingTreeRefresh.takeAvailable())
                }
            }
        }
    }

    func observeScheduledTasks(reportErrors: Bool = true) async {
        let version = configurationVersion
        var delay = 1
        while !Task.isCancelled && version == configurationVersion {
            do {
                let stream = try await T3CodeBackend.shared.scheduledTaskStream()
                for try await value in stream {
                    guard !Task.isCancelled, version == configurationVersion else { return }
                    guard let rows = value.field("tasks")?.arrayValue else { continue }
                    scheduledTasks = rows.compactMap(T3Mapping.scheduledTask)
                    delay = 1
                    if reportErrors { scheduledTaskError = nil }
                }
            } catch {
                guard !Task.isCancelled, version == configurationVersion else { return }
                if reportErrors { scheduledTaskError = error.localizedDescription }
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(30, delay * 2)
        }
    }

    func setScheduledTask(_ task: CodeScheduledTask, enabled: Bool) async {
        do {
            try await T3CodeBackend.shared.setScheduledTask(id: task.id, enabled: enabled)
        } catch {
            scheduledTaskError = error.localizedDescription
        }
    }

    func deleteScheduledTask(_ task: CodeScheduledTask) async {
        do {
            try await T3CodeBackend.shared.deleteScheduledTask(id: task.id)
        } catch {
            scheduledTaskError = error.localizedDescription
        }
    }

    func runScheduledTaskNow(_ task: CodeScheduledTask) async {
        do {
            try await T3CodeBackend.shared.runScheduledTaskNow(id: task.id)
        } catch {
            scheduledTaskError = error.localizedDescription
        }
    }

    // MARK: - 项目

    @discardableResult
    func renameProject(_ project: CodeProject, title: String) async -> Bool {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != project.title else { return true }
        do {
            try await T3CodeBackend.shared.renameProject(id: project.id, title: clean)
            if let index = projects.firstIndex(where: { $0.id == project.id }) {
                projects[index].title = clean
            }
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    func browseDirectories(partialPath: String) async throws -> T3CodeBackend.T3BrowseResult {
        try await T3CodeBackend.shared.browseDirectory(partialPath: partialPath)
    }

    @discardableResult
    func createNewProject(name: String) async -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            sessionError = "请输入项目名称。"
            return false
        }
        do {
            _ = try await T3CodeBackend.shared.createNewProject(name: cleanName)
            await refreshAll(silent: true)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func cloneProject(
        title: String,
        destinationPath: String,
        remoteUrl: String? = nil,
        provider: String? = nil,
        repository: String? = nil,
        cloneProtocol: String? = nil
    ) async -> Bool {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanDest = destinationPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanDest.isEmpty else {
            sessionError = "请先填写仓库信息并选择保存目录。"
            return false
        }
        do {
            _ = try await T3CodeBackend.shared.startProjectClone(
                title: cleanTitle,
                destinationPath: cleanDest,
                remoteUrl: remoteUrl,
                provider: provider,
                repository: repository,
                cloneProtocol: cloneProtocol
            )
            await refreshAll(silent: true)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func createProject(title: String, path: String) async -> Bool {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, !cleanPath.isEmpty else {
            sessionError = "项目名称和路径都要填。"
            return false
        }
        do {
            _ = try await T3CodeBackend.shared.createProject(title: cleanTitle, workspaceRoot: cleanPath)
            await refreshAll(silent: true)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func deleteProject(_ project: CodeProject) async -> Bool {
        do {
            try await T3CodeBackend.shared.deleteProject(id: project.id)
            projects.removeAll { $0.id == project.id }
            sessions.removeAll { $0.projectId == project.id }
            await refreshAll(silent: true)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    /// 旧版本的并发下载可能混入其他图片的字节，图片使用新缓存键重新取原件。
    func attachmentData(id: String, image: CodeTimelineAttachment? = nil) async -> Data? {
        let source = diskCache
        let key = image == nil ? id : "image-v2:" + id
        func valid(_ data: Data) -> Bool {
            guard let image else { return true }
            if let size = image.sizeBytes, size > 0, size != data.count { return false }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetCount(source) > 0 else { return false }
            return CGImageSourceGetStatus(source) == .statusComplete
        }
        if let cached = attachmentCache[key], valid(cached) { return cached }
        let disk = await source.loadAttachment(id: key)
        guard source === diskCache, !Task.isCancelled else { return nil }
        if let disk, valid(disk) {
            attachmentCache[key] = disk
            return disk
        }
        guard let data = try? await T3CodeBackend.shared.attachmentData(attachmentId: id),
              source === diskCache, !Task.isCancelled, valid(data) else { return nil }
        attachmentCache[key] = data
        Task.detached(priority: .utility) {
            await source.saveAttachment(id: key, data: data)
        }
        return data
    }

    /// 非图片附件：下到临时目录后交给系统预览。
    func attachmentFileURL(id: String, name: String) async -> URL? {
        guard let data = await attachmentData(id: id) else { return nil }
        let safe = name.replacingOccurrences(of: "/", with: "_")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(safe)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            sessionError = error.localizedDescription
            return nil
        }
    }

    // MARK: - 消息队列

    func editQueuedRun(_ run: CodeQueuedRun, text: String) async {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        await performQueueChange(.edit(id: run.id, text: clean))
    }

    func cancelQueuedRun(_ run: CodeQueuedRun) async { await performQueueChange(.cancel(id: run.id)) }
    func promoteQueuedRun(_ run: CodeQueuedRun) async { await performQueueChange(.promote(id: run.id)) }
    func startQueuedRun(_ run: CodeQueuedRun) async { await performQueueChange(.start(id: run.id)) }
    func moveQueuedRun(_ run: CodeQueuedRun, up: Bool) async { await performQueueChange(.move(id: run.id, up: up)) }
    func resumeQueue() async { await performQueueChange(.resume) }

    private func performQueueChange(_ change: T3QueueChange) async {
        guard let sid = activeSession?.id else { return }
        let generation = sessionLoadGeneration
        let version = configurationVersion
        let host = Self.currentHost
        do {
            try await T3CodeBackend.shared.changeQueue(sessionId: sid, expectedHost: host, change: change)
        } catch is CancellationError {
            return
        } catch {
            guard sessionLoadGeneration == generation, configurationVersion == version,
                  activeSession?.id == sid, Self.currentHost == host else { return }
            sessionError = error.localizedDescription
        }
    }

    // MARK: - 离线待发件箱（Pending Outbox）

    func attachmentDraft(for sessionID: String) -> [CodeAttachmentUpload] {
        attachmentDrafts[sessionID] ?? []
    }

    func setAttachmentDraft(_ items: [CodeAttachmentUpload], for sessionID: String) {
        guard !items.isEmpty || attachmentDrafts[sessionID] != nil else { return }
        attachmentDrafts[sessionID] = items.isEmpty ? nil : items
        let write = persistPendingSubmissions()
        let source = diskCache
        Task {
            if !(await write.value), source === diskCache { sessionError = "附件草稿保存失败，请检查可用空间。" }
        }
    }

    func startAttachmentUpload(_ id: UUID, sessionID: String) {
        guard var items = attachmentDrafts[sessionID],
              let index = items.firstIndex(where: { $0.id == id && $0.uploadedAttachmentId == nil }),
              uploads[id] == nil else { return }
        items[index].uploadState = .uploading
        attachmentDrafts[sessionID] = items
        _ = uploadTask(items[index], sessionID: sessionID)
    }

    // 输入框和发件箱共用同一份上传回执，视图消失不取消任务。
    private func uploadTask(_ item: CodeAttachmentUpload, sessionID: String) -> Task<UploadReceipt, Error> {
        let id = item.id
        if let existing = uploads[id] { return existing }
        let source = diskCache
        let host = Self.currentHost
        uploadPercent[id] = 0
        let task = Task<UploadReceipt, Error> { [self] in
            defer {
                if source === diskCache {
                    uploads[id] = nil
                    uploadPercent[id] = nil
                }
            }
            do {
                let receipt = try await T3CodeBackend.shared.uploadAttachment(item, expectedHost: host) { [weak self] percent in
                    Task { @MainActor in
                        guard let self, source === self.diskCache, self.uploads[id] != nil,
                              percent > (self.uploadPercent[id] ?? 0) else { return }
                        self.uploadPercent[id] = percent
                    }
                }
                try Task.checkCancellation()
                guard source === diskCache else { throw CancellationError() }
                if var items = attachmentDrafts[sessionID], let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].uploadedAttachmentId = receipt.attachmentId
                    items[index].uploadedSizeBytes = receipt.sizeBytes
                    items[index].uploadState = .uploaded
                    setAttachmentDraft(items, for: sessionID)
                }
                // 同一消息中的第二个视频可能比第一个更早完成。
                for i in pendingSubmissions.indices {
                    if let j = pendingSubmissions[i].attachments.firstIndex(where: { $0.id == id }) {
                        pendingSubmissions[i].attachments[j].uploadedAttachmentId = receipt.attachmentId
                        pendingSubmissions[i].attachments[j].uploadedSizeBytes = receipt.sizeBytes
                        pendingSubmissions[i].attachments[j].uploadState = .uploaded
                        persistPendingSubmissions()
                    }
                }
                return receipt
            } catch {
                if source === diskCache, var items = attachmentDrafts[sessionID],
                   let index = items.firstIndex(where: { $0.id == id }) {
                    items[index].uploadState = linkPhase.isConnected ? .failed(error.localizedDescription) : .idle
                    attachmentDrafts[sessionID] = items
                }
                throw error
            }
        }
        uploads[id] = task
        return task
    }

    func discardAttachment(_ item: CodeAttachmentUpload) {
        guard !pendingSubmissions.contains(where: { $0.attachments.contains { $0.id == item.id } }),
              !attachmentDrafts.values.contains(where: { $0.contains { $0.id == item.id } }) else { return }
        uploads[item.id]?.cancel()
        if let file = item.localFileURL,
           file.deletingLastPathComponent().standardizedFileURL == CodeAttachmentUpload.mediaDirectory.standardizedFileURL {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func deliveryLabel(_ entry: CodePendingSubmission) -> String {
        if entry.status == .waitingForConnection && linkPhase.isConnected {
            return uploadRetries[entry.id] == nil ? "等待发送" : "上传中断，准备重试（\(uploadRetries[entry.id] ?? 0)/3）"
        }
        if entry.status == .uploadingAttachments,
           let i = entry.attachments.firstIndex(where: { $0.uploadedAttachmentId == nil }) {
            let percent = uploadPercent[entry.attachments[i].id] ?? 0
            return "上传附件 \(i + 1)/\(entry.attachments.count) · " + (percent == 100 ? "等待服务器确认" : "\(percent)%")
        }
        return entry.status.label
    }

    func pendingSubmissions(for sessionID: String) -> [CodePendingSubmission] {
        pendingSubmissions.filter { $0.sessionID == sessionID }
    }

    @discardableResult
    private func persistPendingSubmissions() -> Task<Bool, Never> {
        let snapshot = pendingSubmissions
        let drafts = attachmentDrafts
        let file = T3OutboxJournal.fileURL(scope: diskCache.scope)
        let previous = pendingWriteTask
        let write = Task.detached(priority: .utility) {
            // Detached encoders can finish in reverse order; only the newest snapshot may win.
            _ = await previous?.value
            do {
                try T3OutboxJournal.save(snapshot, drafts: drafts, at: file)
                return true
            } catch {
                return false
            }
        }
        pendingWriteTask = write
        return write
    }

    func enqueuePendingSubmission(
        sessionID: String,
        text: String,
        mode: String,
        attachments: [CodeAttachmentUpload],
        fileQuotes: [CodeFileQuote] = [],
        status: CodePendingSubmissionStatus = .waitingForConnection
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty || !fileQuotes.isEmpty else { return }
        let entry = CodePendingSubmission(
            sessionID: sessionID,
            text: trimmed,
            mode: mode,
            attachments: attachments,
            fileQuotes: fileQuotes,
            status: status
        )
        pendingSubmissions.append(entry)
        if !attachments.isEmpty {
            let sent = Set(attachments.map(\.id))
            let kept = attachmentDraft(for: sessionID).filter { !sent.contains($0.id) }
            attachmentDrafts[sessionID] = kept.isEmpty ? nil : kept
        }
        persistPendingSubmissions()
        if linkPhase.isConnected {
            schedulePendingFlush()
        }
    }

    func restorePendingAttachments(_ id: UUID) {
        guard let entry = pendingSubmissions.first(where: { $0.id == id }),
              !entry.status.isBusy, attachmentDraft(for: entry.sessionID).isEmpty else { return }
        attachmentDrafts[entry.sessionID] = entry.attachments.isEmpty ? nil : entry.attachments
        removePendingSubmission(id, discardMedia: false)
    }

    func removePendingSubmission(_ id: UUID, discardMedia: Bool = true) {
        let items = pendingSubmissions.first(where: { $0.id == id })?.attachments ?? []
        pendingSubmissions.removeAll { $0.id == id }
        uploadRetries[id] = nil
        let write = persistPendingSubmissions()
        let source = diskCache
        if discardMedia && !items.isEmpty {
            Task {
                guard await write.value, source === diskCache else { return }
                for item in items { discardAttachment(item) }
            }
        }
    }

    func schedulePendingFlush(after delay: Duration = .zero) {
        guard pendingFlushTask == nil, linkPhase.isConnected,
              pendingSubmissions.contains(where: { $0.status == .waitingForConnection }) else { return }
        let source = diskCache
        pendingFlushTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: delay) } catch { return }
            await self.flushPendingSubmissions()
            guard !Task.isCancelled, self.diskCache === source else { return }
            self.pendingFlushTask = nil
            // A lost acknowledgement can time out while the socket looks healthy.
            // Back off rather than waiting forever for a link-state transition.
            if self.pendingSubmissions.contains(where: { $0.status == .waitingForConnection }) {
                self.pendingRetryCount = min(self.pendingRetryCount + 1, 4)
                let delayMs = 700 * (1 << self.pendingRetryCount)
                self.schedulePendingFlush(after: .milliseconds(delayMs))
            } else {
                self.pendingRetryCount = 0
            }
        }
    }

    func retryPendingSubmission(_ id: UUID) async {
        guard let idx = pendingSubmissions.firstIndex(where: { $0.id == id }),
              !pendingSubmissions[idx].status.isBusy else { return }
        // The explicit retry is the user's choice after checking whether the old client sent it.
        uploadRetries[id] = nil
        pendingSubmissions[idx].deliveryProtocol = 1
        pendingSubmissions[idx].status = .waitingForConnection
        persistPendingSubmissions()
        schedulePendingFlush()
    }

    func flushPendingSubmissions() async {
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured, linkPhase.isConnected else { return }
        let targetIDs = pendingSubmissions.filter { $0.status == .waitingForConnection }.map(\.id)
        let source = diskCache
        let host = Self.currentHost
        for id in targetIDs {
            guard !Task.isCancelled, source === diskCache, linkPhase.isConnected else { break }
            if case .waiting = await deliverPendingSubmission(id, source: source, host: host) { break }
        }
    }

    private enum PendingDelivery {
        case sent, waiting, gone
        case rejected(String)
    }

    private func deliverPendingSubmission(_ id: UUID, source: CodeDiskCache, host: String) async -> PendingDelivery {
        guard source === diskCache, Self.currentHost == host,
              let index = pendingSubmissions.firstIndex(where: { $0.id == id }),
              pendingSubmissions[index].status == .waitingForConnection else { return .gone }
        let thread = pendingSubmissions[index].sessionID
        if pendingSubmissions[..<index].contains(where: {
            $0.sessionID == thread && ($0.status == .waitingForConnection || $0.status.isBusy)
        }) { return .waiting }
        guard pendingSubmissions[index].deliveryProtocol == 1 else {
            pendingSubmissions[index].restoreForDelivery()
            persistPendingSubmissions()
            return .rejected("请核对升级前的待发消息。")
        }

        func failed(_ error: Error) -> PendingDelivery {
            guard source === diskCache, Self.currentHost == host,
                  let current = pendingSubmissions.firstIndex(where: { $0.id == id }) else { return .gone }
            if !Task.isCancelled, linkPhase.isConnected, pendingSubmissions[current].status == .uploadingAttachments,
               Self.isTransientNetworkError(error) {
                uploadRetries[id, default: 0] += 1
                if (uploadRetries[id] ?? 0) > 3 {
                    let reason = "上传多次中断：" + error.localizedDescription
                    pendingSubmissions[current].status = .failed(reason)
                    persistPendingSubmissions()
                    return .rejected(reason)
                }
            }
            if Task.isCancelled || Self.isTransientNetworkError(error) {
                pendingSubmissions[current].status = .waitingForConnection
                persistPendingSubmissions()
                return .waiting
            }
            let reason = error.localizedDescription
            pendingSubmissions[current].status = .failed(reason)
            persistPendingSubmissions()
            return .rejected(reason)
        }

        pendingSubmissions[index].status = .uploadingAttachments
        let attachmentCount = pendingSubmissions[index].attachments.count
        do {
            for offset in 0..<attachmentCount {
                guard source === diskCache, Self.currentHost == host,
                      let current = pendingSubmissions.firstIndex(where: { $0.id == id }) else { return .gone }
                try Task.checkCancellation()
                let attachment = pendingSubmissions[current].attachments[offset]
                guard attachment.uploadedAttachmentId == nil else { continue }
                let uploaded = try await uploadTask(attachment, sessionID: thread).value
                guard source === diskCache, Self.currentHost == host,
                      let updated = pendingSubmissions.firstIndex(where: { $0.id == id }) else { return .gone }
                pendingSubmissions[updated].attachments[offset].uploadedAttachmentId = uploaded.attachmentId
                pendingSubmissions[updated].attachments[offset].uploadedSizeBytes = uploaded.sizeBytes
                pendingSubmissions[updated].attachments[offset].uploadState = .uploaded
            }

            guard source === diskCache, Self.currentHost == host,
                  let ready = pendingSubmissions.firstIndex(where: { $0.id == id }) else { return .gone }
            uploadRetries[id] = nil
            pendingSubmissions[ready].status = .sending
            let entry = pendingSubmissions[ready]
            // Record the exact send before a mutating RPC. A crash after T3 accepted the
            // message can now only retry the same command, with the same attachment IDs.
            guard await persistPendingSubmissions().value else {
                throw NSError(domain: "TokenBoardOutbox", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "无法保存待发消息，尚未发送。"
                ])
            }
            guard source === diskCache, Self.currentHost == host,
                  pendingSubmissions.contains(where: { $0.id == id }) else { return .gone }
            try Task.checkCancellation()
            try await T3CodeBackend.shared.sendMessage(entry, expectedHost: host)
            guard source === diskCache, Self.currentHost == host else { return .gone }
            removePendingSubmission(id)
            // Only the T3 stream decides whether an accepted message started a run or queued.
            return .sent
        } catch {
            return failed(error)
        }
    }

    static func isTransientNetworkError(_ error: Error) -> Bool {
        if let t3 = error as? T3CodeError {
            switch t3 {
            case .disconnected, .timeout: return true
            default: return false
            }
        }
        if let urlErr = error as? URLError {
            switch urlErr.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed:
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - 提示词暂存箱（Prompt Stash）

    func stashedPrompts(for sessionID: String?) -> [CodeStashedPrompt] {
        guard let sessionID else { return stashedPrompts }
        let local = stashedPrompts.filter { $0.sessionID == sessionID }
        let others = stashedPrompts.filter { $0.sessionID != sessionID }
        return local + others
    }

    func stashPrompt(_ rawText: String, sessionID: String?) {
        let clean = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        // 避免重复暂存完全相同的内容：把已有的提到最前。
        stashedPrompts.removeAll { $0.text == clean }
        stashedPrompts.insert(CodeStashedPrompt(sessionID: sessionID, text: clean), at: 0)
        if stashedPrompts.count > 30 {
            stashedPrompts = Array(stashedPrompts.prefix(30))
        }
        persistStashedPrompts()
    }

    func removeStashedPrompt(_ id: UUID) {
        stashedPrompts.removeAll { $0.id == id }
        persistStashedPrompts()
    }

    private func persistStashedPrompts() {
        let snapshot = stashedPrompts
        let promptStashKey = self.promptStashKey
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: promptStashKey)
            }
        }
    }

    // MARK: - 重新生成标题 & 已处理状态切换

    func regenerateCurrentSessionTitle() async {
        guard let sid = activeSession?.id else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        regeneratingTitleSessionIDs.insert(sid)
        defer { regeneratingTitleSessionIDs.remove(sid) }
        do {
            try await T3CodeBackend.shared.regenerateTitle(sessionId: sid)
        } catch {
            if activeSession?.id == sid {
                sessionError = "重新生成标题失败：\(error.localizedDescription)"
            }
        }
    }

    func toggleCurrentSessionSettled() async {
        guard let session = activeSession else { return }
        let nextSettled = session.settled != true
        let action = nextSettled ? "settle" : "unsettle"
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.settled = nextSettled
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].settled = nextSettled
            }
            return
        }
        #endif
        do {
            try await T3CodeBackend.shared.organizeThread(id: session.id, action: action)
            if activeSession?.id == session.id {
                activeSession?.settled = nextSettled
            }
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].settled = nextSettled
            }
        } catch {
            if activeSession?.id == session.id {
                sessionError = error.localizedDescription
            }
        }
    }

    // MARK: - 限额自动继续（Rate-Limit Auto-Continue）

    func toggleAutoResumeForActiveSession() async {
        guard !isUpdatingLimitRecovery,
              let session = activeSession,
              let resetAt = session.effectiveLimitResetAt,
              let runId = session.limitRecovery?.runId ?? session.latestRunId, !runId.isEmpty
        else { return }
        let nextAutoResume = !session.isAutoResumeScheduled
        let nextRecovery = CodeLimitRecovery(runId: runId, resetAt: resetAt, autoResume: nextAutoResume)
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.limitRecovery = nextRecovery
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].limitRecovery = nextRecovery
            }
            return
        }
        #endif
        isUpdatingLimitRecovery = true
        defer { isUpdatingLimitRecovery = false }
        do {
            try await T3CodeBackend.shared.updateLimitRecovery(
                sessionId: session.id,
                runId: runId,
                resetAt: resetAt,
                autoResume: nextAutoResume
            )
            if activeSession?.id == session.id {
                activeSession?.limitRecovery = nextRecovery
            }
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].limitRecovery = nextRecovery
            }
        } catch {
            if activeSession?.id == session.id {
                sessionError = error.localizedDescription
            }
        }
    }

    func snoozeLimitedActiveSession() async {
        guard !isUpdatingLimitRecovery,
              let session = activeSession,
              let resetAt = session.effectiveLimitResetAt,
              let runId = session.limitRecovery?.runId ?? session.latestRunId, !runId.isEmpty
        else { return }
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.snoozedUntil = resetAt
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].snoozedUntil = resetAt
            }
            return
        }
        #endif
        isUpdatingLimitRecovery = true
        defer { isUpdatingLimitRecovery = false }
        do {
            try await T3CodeBackend.shared.updateLimitRecovery(
                sessionId: session.id,
                runId: runId,
                resetAt: resetAt,
                autoResume: session.isAutoResumeScheduled,
                snooze: true
            )
            if activeSession?.id == session.id {
                activeSession?.snoozedUntil = resetAt
            }
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].snoozedUntil = resetAt
            }
        } catch {
            if activeSession?.id == session.id {
                sessionError = error.localizedDescription
            }
        }
    }

    func wakeSnoozedActiveSession() async {
        guard !isUpdatingLimitRecovery, let session = activeSession else { return }
        #if DEBUG
        if isDebugDemoMode {
            activeSession?.snoozedUntil = nil
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].snoozedUntil = nil
            }
            return
        }
        #endif
        isUpdatingLimitRecovery = true
        defer { isUpdatingLimitRecovery = false }
        do {
            try await T3CodeBackend.shared.organizeThread(id: session.id, action: "unsnooze")
            if activeSession?.id == session.id {
                activeSession?.snoozedUntil = nil
            }
            if let i = sessions.firstIndex(where: { $0.id == session.id }) {
                sessions[i].snoozedUntil = nil
            }
        } catch {
            if activeSession?.id == session.id {
                sessionError = error.localizedDescription
            }
        }
    }

    func setAutoResumeLimitedThreads(_ enabled: Bool) async {
        let previous = autoResumeLimitedThreads
        autoResumeLimitedThreads = enabled
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else {
            autoResumeLimitedThreads = previous
            sessionError = "尚未连接 T3，无法更新设置。"
            return
        }
        do {
            let confirmed = try await T3CodeBackend.shared.setAutoResumeLimitedThreads(enabled)
            autoResumeLimitedThreads = confirmed
        } catch {
            autoResumeLimitedThreads = previous
            sessionError = "更新限额自动继续设置失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 建议下一条提示词

    var visiblePromptSuggestion: CodePromptSuggestion? {
        guard let sug = activePromptSuggestion else { return nil }
        if dismissedPromptSuggestionRunID == sug.runId { return nil }
        guard CodePromptSuggestion.normalizedText(sug.text) != nil else { return nil }
        return sug
    }

    func dismissActivePromptSuggestion() {
        if let sug = activePromptSuggestion {
            dismissedPromptSuggestionRunID = sug.runId
        }
    }

    func setPromptSuggestionsEnabled(_ enabled: Bool) async {
        let previous = promptSuggestionsEnabled
        promptSuggestionsEnabled = enabled
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else {
            promptSuggestionsEnabled = previous
            sessionError = "尚未连接 T3，无法更新设置。"
            return
        }
        do {
            let confirmed = try await T3CodeBackend.shared.setPromptSuggestionsEnabled(enabled)
            promptSuggestionsEnabled = confirmed
            if !confirmed {
                activePromptSuggestion = nil
            } else if let sid = activeSession?.id {
                startPromptSuggestionObservation(for: sid)
            }
        } catch {
            promptSuggestionsEnabled = previous
            sessionError = "更新建议提示词设置失败：\(error.localizedDescription)"
        }
    }

    private func stopPromptSuggestionObservation() {
        promptSuggestionTask?.cancel()
        promptSuggestionTask = nil
        activePromptSuggestion = nil
        dismissedPromptSuggestionRunID = nil
    }

    private func startPromptSuggestionObservation(for sessionId: String) {
        promptSuggestionTask?.cancel()
        promptSuggestionTask = nil
        activePromptSuggestion = nil
        dismissedPromptSuggestionRunID = nil
        // 对齐 T3 ChatView：仅在 promptSuggestionsEnabled 开启且非只读时才建立订阅。
        guard promptSuggestionsEnabled, activeSession?.readOnly != true else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        let version = configurationVersion
        promptSuggestionTask = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                guard let self, self.isForeground, self.activeSession?.id == sessionId,
                      self.configurationVersion == version else { break }
                do {
                    let stream = try await T3CodeBackend.shared.promptSuggestionStream(sessionId: sessionId)
                    delay = 1
                    for try await suggestion in stream {
                        guard !Task.isCancelled, self.activeSession?.id == sessionId else { return }
                        if let suggestion {
                            if self.activePromptSuggestion?.runId != suggestion.runId {
                                self.dismissedPromptSuggestionRunID = nil
                            }
                            self.activePromptSuggestion = suggestion
                        } else {
                            self.activePromptSuggestion = nil
                        }
                    }
                } catch {
                    if Task.isCancelled { break }
                }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(15, delay * 2)
            }
        }
    }

    // MARK: - 撤销上一轮检查点 & 标签

    func refreshRollbackAvailability(for sessionId: String) {
        Task { [weak self] in
            let info = await T3CodeBackend.shared.latestCheckpointInfo(sessionId: sessionId)
            guard let self, self.activeSession?.id == sessionId else { return }
            self.canRollbackActiveSession = (info != nil)
        }
    }

    func rollbackActiveSessionLatestTurn(restoreFiles: Bool = true) async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.rollbackLatestCheckpoint(sessionId: sid, restoreFiles: restoreFiles)
            refreshRollbackAvailability(for: sid)
        } catch {
            sessionError = "撤销上一轮失败：\(error.localizedDescription)"
        }
    }

    func setSessionTag(id: String, tag: String, tagged: Bool = true) async {
        do {
            try await T3CodeBackend.shared.setThreadTag(sessionId: id, tag: tag, tagged: tagged)
        } catch {
            sessionError = "更新标签失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 工作流（Workflows）

    func startWorkflowCountsObservation() {
        guard isConfigured, workflowCountsTask == nil else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        let version = configurationVersion
        workflowCountsTask = Task { [weak self] in
            var delay = 2
            while !Task.isCancelled {
                guard let self, self.isConfigured, self.configurationVersion == version else { break }
                do {
                    let stream = try await T3CodeBackend.shared.workflowCountsStream()
                    delay = 2
                    for try await counts in stream {
                        guard !Task.isCancelled, self.configurationVersion == version else { return }
                        if self.workflowCounts != counts { self.workflowCounts = counts }
                    }
                } catch {
                    if Task.isCancelled { break }
                }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(30, delay * 2)
            }
        }
    }

    func observeWorkflows() async {
        let version = configurationVersion
        var delay = 1
        var runsById: [String: CodeWorkflowRun] = [:]
        var questionsById: [String: CodeWorkflowQuestion] = [:]
        while !Task.isCancelled && version == configurationVersion {
            do {
                let stream = try await T3CodeBackend.shared.workflowsStream()
                for try await value in stream {
                    guard !Task.isCancelled, version == configurationVersion else { return }
                    delay = 1
                    workflowError = nil
                    if value.t3String("_tag") == "changed" {
                        for item in value.t3Array("runs") {
                            if let run = T3CodeBackend.parseWorkflowRun(item) { runsById[run.id] = run }
                        }
                        for removed in value.t3Array("removed") {
                            if let id = removed.stringValue ?? removed.t3String("id") { runsById.removeValue(forKey: id) }
                        }
                        for item in value.t3Array("questions") {
                            if let q = T3CodeBackend.parseWorkflowQuestion(item) { questionsById[q.id] = q }
                        }
                        for closed in value.t3Array("closed") {
                            if let id = closed.stringValue ?? closed.t3String("id") {
                                questionsById.removeValue(forKey: id)
                            } else if let runId = closed.t3String("runId"), let name = closed.t3String("name") {
                                questionsById.removeValue(forKey: "\(runId)::\(name)")
                            }
                        }
                    } else {
                        runsById.removeAll()
                        questionsById.removeAll()
                        for item in value.t3Array("runs") {
                            if let run = T3CodeBackend.parseWorkflowRun(item) { runsById[run.id] = run }
                        }
                        for item in value.t3Array("questions") {
                            if let q = T3CodeBackend.parseWorkflowQuestion(item) { questionsById[q.id] = q }
                        }
                    }
                    workflowRuns = runsById.values.sorted { ($0.updatedAt ?? $0.createdAt ?? "") > ($1.updatedAt ?? $1.createdAt ?? "") }
                    workflowQuestions = questionsById.values.sorted { ($0.createdAt ?? "") < ($1.createdAt ?? "") }
                }
            } catch {
                guard !Task.isCancelled, version == configurationVersion else { return }
                workflowError = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(30, delay * 2)
        }
    }

    func fetchWorkflowDetail(runId: String) async -> CodeWorkflowDetail? {
        try? await T3CodeBackend.shared.getWorkflowDetail(runId: runId)
    }

    func answerWorkflowQuestion(runId: String, name: String, choice: String, reason: String?) async {
        do {
            try await T3CodeBackend.shared.answerWorkflowQuestion(runId: runId, name: name, choice: choice, reason: reason)
            workflowError = nil
        } catch {
            workflowError = "提交审批失败：\(error.localizedDescription)"
        }
    }

    func resumeWorkflow(runId: String) async {
        do {
            try await T3CodeBackend.shared.resumeWorkflow(runId: runId)
            workflowError = nil
        } catch {
            workflowError = "恢复工作流失败：\(error.localizedDescription)"
        }
    }

    func cancelWorkflow(runId: String, reason: String? = nil) async {
        do {
            try await T3CodeBackend.shared.cancelWorkflow(runId: runId, reason: reason)
            workflowError = nil
        } catch {
            workflowError = "取消工作流失败：\(error.localizedDescription)"
        }
    }

    func updateRuntimeMode(_ mode: String) async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.setRuntimeMode(sessionId: sid, mode: mode)
            activeSession?.runtimeMode = mode
            if let i = sessions.firstIndex(where: { $0.id == sid }) { sessions[i].runtimeMode = mode }
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func updateInteractionMode(_ mode: String) async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.setInteractionMode(sessionId: sid, mode: mode)
            activeSession?.interactionMode = mode
            if let i = sessions.firstIndex(where: { $0.id == sid }) { sessions[i].interactionMode = mode }
        } catch {
            sessionError = error.localizedDescription
        }
    }

    /// 回答智能体的提问；answers 是「问题 id → 选中的值」，可选附带按问题挂载的附件。
    func answerQuestions(
        _ request: CodeApprovalRequest,
        answers: [String: [String]],
        attachmentsByQuestionId: [String: [CodeAttachmentUpload]] = [:]
    ) async {
        guard !isSubmittingApproval,
              let session = activeSession, session.id == request.sessionId,
              pendingApprovals.contains(where: { $0.id == request.id })
        else { return }
        isSubmittingApproval = true
        defer { isSubmittingApproval = false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.respondQuestions(
                sessionId: request.sessionId,
                requestId: request.id,
                answers: answers,
                attachmentsByQuestionId: attachmentsByQuestionId
            )
        } catch {
            sessionError = error.localizedDescription
            return
        }
        pendingApprovals.removeAll { $0.id == request.id }
        activeSession?.awaitingApproval = !pendingApprovals.isEmpty
    }

    /// 按需向 T3 拉取被省略的正文/输出/diff（`orchestration.getTurnItem`）并原地回填时间线。
    @discardableResult
    func hydrateOmittedTurnItem(itemId: String) async -> CodeTimelineItem? {
        guard let sessionId = activeSession?.id, let beforeIndex = timelineOffset(for: itemId) else { return nil }
        let before = timeline[beforeIndex]
        guard before.isContentOmitted || before.toolCall?.isContentOmitted == true else { return before }
        let hydration = TurnItemHydration(generation: sessionLoadGeneration, itemID: itemId)
        guard pendingTurnItemHydrations.insert(hydration).inserted else { return nil }
        defer { pendingTurnItemHydrations.remove(hydration) }
        do {
            guard let hydrated = try await T3CodeBackend.shared.fetchTurnItemDetail(
                threadId: sessionId,
                itemId: itemId
            ), !Task.isCancelled, sessionLoadGeneration == hydration.generation,
               activeSession?.id == sessionId, let index = timelineOffset(for: itemId) else { return nil }
            // A stream event may already have updated the visible row, or the
            // same session may have been closed and reopened during the request.
            let current = timeline[index]
            let currentOmitted = current.isContentOmitted || current.toolCall?.isContentOmitted == true
            let hydratedOmitted = hydrated.isContentOmitted || hydrated.toolCall?.isContentOmitted == true
            guard current == before || (currentOmitted && !hydratedOmitted) else { return current }
            if hydrated != current { replaceTimelineItem(at: index) { $0 = hydrated } }
            return hydrated
        } catch {
            if !Task.isCancelled, sessionLoadGeneration == hydration.generation, activeSession?.id == sessionId {
                sessionError = error.localizedDescription
            }
            return nil
        }
    }

    /// 回复 `secret_request` 凭据请求。
    func answerSecretRequest(
        itemId: String,
        secret: String? = nil,
        values: [String: String]? = nil,
        decline: Bool = false
    ) async -> Bool {
        guard let sessionId = activeSession?.id else { return false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.answerSecretRequest(
                threadId: sessionId,
                turnItemId: itemId,
                secret: secret,
                values: values,
                decline: decline
            )
            if activeSession?.id == sessionId, let idx = timelineOffset(for: itemId) {
                replaceTimelineItem(at: idx) { item in
                    item.secretRequest?.status = decline ? "declined" : "saved"
                }
            }
            return true
        } catch {
            if activeSession?.id == sessionId { sessionError = error.localizedDescription }
            return false
        }
    }

    /// 回复 `feedback_request` 代理反馈上报。
    func answerFeedbackRequest(
        itemId: String,
        send: Bool,
        includeConversation: Bool = false
    ) async -> Bool {
        guard let sessionId = activeSession?.id else { return false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.answerFeedbackRequest(
                threadId: sessionId,
                turnItemId: itemId,
                send: send,
                includeConversation: includeConversation
            )
            if activeSession?.id == sessionId, let idx = timelineOffset(for: itemId) {
                replaceTimelineItem(at: idx) { item in
                    item.feedbackRequest?.status = send ? "sent" : "declined"
                }
            }
            return true
        } catch {
            if activeSession?.id == sessionId { sessionError = error.localizedDescription }
            return false
        }
    }

    /// 回复 `link_request` 跨机关联请求。
    func recordLinkRequestDecision(
        itemId: String,
        info: CodeLinkRequestInfo,
        status: String
    ) async -> Bool {
        guard let sessionId = activeSession?.id else { return false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.recordLinkRequestDecision(
                threadId: sessionId,
                turnItemId: itemId,
                info: info,
                status: status
            )
            if activeSession?.id == sessionId, let idx = timelineOffset(for: itemId) {
                replaceTimelineItem(at: idx) { item in
                    item.linkRequest?.status = status
                }
            }
            return true
        } catch {
            if activeSession?.id == sessionId { sessionError = error.localizedDescription }
            return false
        }
    }

    /// 回复 `handoff_request` 跨机移交请求。
    func recordHandoffRequestDecision(
        itemId: String,
        info: CodeHandoffRequestInfo,
        status: String
    ) async -> Bool {
        guard let sessionId = activeSession?.id else { return false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.recordHandoffRequestDecision(
                threadId: sessionId,
                turnItemId: itemId,
                info: info,
                status: status
            )
            if activeSession?.id == sessionId, let idx = timelineOffset(for: itemId) {
                replaceTimelineItem(at: idx) { item in
                    item.handoffRequest?.status = status
                }
            }
            return true
        } catch {
            if activeSession?.id == sessionId { sessionError = error.localizedDescription }
            return false
        }
    }

    /// 按计划实施（触发 `sourcePlanRef` + 可选 `freshContext`）。
    func implementPlan(planId: String, freshContext: Bool) async -> Bool {
        guard let sessionId = activeSession?.id else { return false }
        sessionError = nil
        do {
            try await T3CodeBackend.shared.implementPlan(
                sessionId: sessionId,
                planId: planId,
                freshContext: freshContext
            )
            return true
        } catch {
            if activeSession?.id == sessionId { sessionError = error.localizedDescription }
            return false
        }
    }

    func dismissQuestion(_ request: CodeApprovalRequest) async {
        guard !isSubmittingApproval,
              let session = activeSession, session.id == request.sessionId
        else { return }
        isSubmittingApproval = true
        defer { isSubmittingApproval = false }
        do {
            try await T3CodeBackend.shared.dismissQuestion(sessionId: request.sessionId, requestId: request.id)
        } catch {
            sessionError = error.localizedDescription
            return
        }
        pendingApprovals.removeAll { $0.id == request.id }
        activeSession?.awaitingApproval = !pendingApprovals.isEmpty
    }

    func loadDiff(path: String? = nil) async {
        guard let sid = activeSession?.id else { return }
        #if DEBUG
        if isDebugDemoMode {
            currentDiff = CodeDemoFixtures.demoDiff
            return
        }
        #endif
        isDiffLoading = true
        diffError = nil
        defer { isDiffLoading = false }
        do {
            let diff = try await T3CodeBackend.shared.fetchDiff(sessionId: sid, path: path)
            guard activeSession?.id == sid else { return }
            currentDiff = diff
            activeSession?.gitAdded = diff.totalAdded
            activeSession?.gitRemoved = diff.totalRemoved
        } catch {
            if activeSession?.id == sid { diffError = error.localizedDescription }
        }
    }

    // MARK: - Private SSE Stream Handling

    private func applyDetail(
        _ detail: CodeSessionDetailResponse,
        prebuiltGroups: [CodeTimelineGroup]? = nil,
        retainTimeline: Bool = false
    ) {
        activeSession = detail.session
        if !retainTimeline {
            if timeline != detail.timeline {
                setTimeline(detail.timeline, prebuiltGroups: prebuiltGroups)
            }
            hasMoreHistory = detail.hasMoreHistory ?? false
        }
        pendingApprovals = detail.pendingApprovals
        if let queued = detail.queuedRuns { queuedRuns = queued }
        if !detail.commands.isEmpty { availableCommands = detail.commands }
        gitSummary = detail.git
        latestSeq = detail.latestSeq
    }

    private func stopEventStream() {
        flushPendingDeltas()
        streamTask?.cancel()
        streamTask = nil
    }

    private func startEventStream(for sessionId: String) {
        stopEventStream()
        guard activeSession?.readOnly != true else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        startPromptSuggestionObservation(for: sessionId)
        refreshRollbackAvailability(for: sessionId)
        streamTask = Task { [weak self] in
            var backoffSeconds: Double = 1.0
            while !Task.isCancelled {
                guard let self, self.isForeground, self.activeSession?.id == sessionId else { break }
                let stream = T3CodeBackend.shared.streamEvents(sessionId: sessionId, afterSeq: self.latestSeq)
                do {
                    for try await evt in stream {
                        backoffSeconds = 1.0
                        guard !Task.isCancelled, self.activeSession?.id == sessionId else { break }
                        await self.handleSSEEvent(evt)
                    }
                } catch {
                    if Task.isCancelled { break }
                    if let codeErr = error as? T3CodeError {
                        switch codeErr {
                        case .notConfigured, .missingToken:
                            self.sessionError = codeErr.errorDescription
                            return
                        case .httpStatus(let code, _) where code == 401 || code == 403 || code == 404:
                            self.sessionError = codeErr.errorDescription
                            return
                        default:
                            break
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(backoffSeconds))
                backoffSeconds = min(10.0, backoffSeconds * 1.8)
            }
        }
    }

    private func handleSSEEvent(_ evt: CodeSSEEvent) async {
        if evt.type != "timeline_sync", let seq = evt.seq {
            latestSeq = max(latestSeq, seq)
        }
        if evt.type != "thinking_delta" && evt.type != "text_delta" && evt.type != "heartbeat" {
            flushPendingDeltas()
        }
        let payload = evt.data?.objectValue ?? [:]
        switch evt.type {
        case "heartbeat":
            break
        case "clients_changed":
            if let cnt = payload["activeClients"]?.intValue {
                activeSession?.activeClients = cnt
            }
            if case .array(let arr) = payload["clientKinds"] {
                activeSession?.clientKinds = arr.compactMap(\.stringValue)
            }
        case "status_changed":
            let wasRunning = activeSession?.running ?? false
            var finishedTurn = false
            if let running = payload["running"]?.boolValue {
                activeSession?.running = running
                if let sid = activeSession?.id, let i = sessions.firstIndex(where: { $0.id == sid }) {
                    sessions[i].running = running
                }
                if wasRunning && !running {
                    finishedTurn = true
                }
            }
            if let awaiting = payload["awaitingApproval"]?.boolValue {
                activeSession?.awaitingApproval = awaiting
                if let sid = activeSession?.id, let i = sessions.firstIndex(where: { $0.id == sid }) {
                    sessions[i].awaitingApproval = awaiting
                }
            }
            if let ctx = payload["contextTokens"]?.intValue {
                activeSession?.contextTokens = ctx
            }
            if let win = payload["contextWindow"]?.intValue {
                activeSession?.contextWindow = win
            }
            if let turnDur = payload["turnDurationMs"]?.intValue {
                if let idx = timeline.lastIndex(where: { $0.role == "assistant" }), timeline[idx].durationMs == nil {
                    replaceTimelineItem(at: idx) { $0.durationMs = Double(turnDur) }
                }
            }
            if finishedTurn, let sid = activeSession?.id {
                let host = Self.currentHost
                let version = configurationVersion
                let sessionGeneration = sessionLoadGeneration
                if let cwd = activeSession?.cwd, !cwd.isEmpty {
                    workingTreeRefresh.prioritize(cwd)
                    startWorkingTreeRefreshIfNeeded()
                }
                Task { [weak self] in
                    if let updatedDiff = try? await T3CodeBackend.shared.fetchDiff(sessionId: sid, expectedHost: host),
                       let self, self.configurationVersion == version, Self.currentHost == host,
                       self.sessionLoadGeneration == sessionGeneration, self.activeSession?.id == sid {
                        self.currentDiff = updatedDiff
                        self.activeSession?.gitAdded = updatedDiff.totalAdded
                        self.activeSession?.gitRemoved = updatedDiff.totalRemoved
                    }
                }
            }
        case "user_message":
            let id = payload["id"]?.stringValue ?? "sse-u-\(evt.seq ?? Int.random(in: 1...9999))"
            let text = payload["text"]?.stringValue ?? ""
            let attached = payload["attachments"]?.decode(as: [CodeTimelineAttachment].self)
            guard (!text.isEmpty || !(attached?.isEmpty ?? true)), !timeline.contains(where: { $0.id == id }) else { return }
            appendTimelineItem(
                CodeTimelineItem(
                    id: id,
                    role: "user",
                    text: text,
                    thinking: "",
                    model: nil,
                    durationMs: nil,
                    tokensBefore: nil,
                    sourceClient: evt.sourceClient ?? "ios",
                    timestamp: evt.timestamp ?? "",
                    toolCall: nil,
                    attachments: attached
                )
            )
            activeSession?.messageCount += 1
            activeSession?.preview = String(text.prefix(100))
        case "assistant_start":
            let mid = payload["messageId"]?.stringValue ?? "sse-a-\(evt.seq ?? 0)"
            streamingAssistantID = mid
            if !timeline.contains(where: { $0.id == mid }) {
                appendTimelineItem(
                    CodeTimelineItem(
                        id: mid,
                        role: "assistant",
                        text: "",
                        thinking: "",
                        model: activeSession?.model,
                        durationMs: nil,
                        tokensBefore: nil,
                        sourceClient: activeSession?.engine ?? "pi",
                        timestamp: evt.timestamp ?? "",
                        toolCall: nil
                    )
                )
            }
        case "thinking_delta":
            let mid = payload["messageId"]?.stringValue ?? streamingAssistantID ?? "live-asst"
            let delta = payload["delta"]?.stringValue ?? ""
            guard !delta.isEmpty else { return }
            enqueueDelta(messageId: mid, thinking: delta, timestamp: evt.timestamp)
        case "text_delta":
            let mid = payload["messageId"]?.stringValue ?? streamingAssistantID ?? "live-asst"
            let delta = payload["delta"]?.stringValue ?? ""
            guard !delta.isEmpty else { return }
            enqueueDelta(messageId: mid, text: delta, timestamp: evt.timestamp)
        case "assistant_done":
            let mid = payload["messageId"]?.stringValue ?? streamingAssistantID ?? "live-asst"
            ensureAssistantItem(id: mid, timestamp: evt.timestamp)
            if let idx = timelineOffset(for: mid) {
                let finalTxt = payload["text"]?.stringValue
                let finalThink = payload["thinking"]?.stringValue
                let duration = payload["durationMs"]?.numberValue
                replaceTimelineItem(at: idx) { item in
                    if let finalTxt, !finalTxt.isEmpty { item.text = finalTxt }
                    if let finalThink, !finalThink.isEmpty { item.thinking = finalThink }
                    if let duration { item.durationMs = duration }
                }
                if let finalTxt, !finalTxt.isEmpty { activeSession?.preview = String(finalTxt.prefix(100)) }
            }
            if let ctx = payload["contextTokens"]?.intValue {
                activeSession?.contextTokens = ctx
            }
            if let win = payload["contextWindow"]?.intValue {
                activeSession?.contextWindow = win
            }
            streamingAssistantID = nil
            if let sid = activeSession?.id {
                Task { [weak self] in
                    if let updatedDiff = try? await T3CodeBackend.shared.fetchDiff(sessionId: sid),
                       self?.activeSession?.id == sid {
                        self?.currentDiff = updatedDiff
                        self?.activeSession?.gitAdded = updatedDiff.totalAdded
                        self?.activeSession?.gitRemoved = updatedDiff.totalRemoved
                    }
                }
            }
        case "tool_update":
            guard let itemId = payload["id"]?.stringValue,
                  let tc = payload["toolCall"]?.decode(as: CodeToolCall.self) else { return }
            if let idx = timelineOffset(for: itemId) {
                replaceTimelineItem(at: idx) { $0.toolCall = tc }
            } else {
                appendTimelineItem(
                    CodeTimelineItem(
                        id: itemId,
                        role: "tool",
                        text: "",
                        thinking: "",
                        model: nil,
                        durationMs: tc.durationMs,
                        tokensBefore: nil,
                        sourceClient: activeSession?.engine ?? "pi",
                        timestamp: evt.timestamp ?? "",
                        toolCall: tc
                    )
                )
            }
        case "timeline_item":
            guard var item = evt.timelineItem ?? payload["item"]?.decode(as: CodeTimelineItem.self) else { return }
            let ordinal = payload["ordinal"]?.intValue ?? item.ordinal
            item.ordinal = ordinal
            let duplicate = item.role == "user"
                ? item.originMessageID.flatMap { timelineGroupIndex.offset(forMessageID: $0) }
                : nil
            if let idx = timelineOffset(for: item.id) ?? duplicate {
                let existing = timeline[idx]
                if item.role == "user" {
                    if item.isAgentMessage == nil { item.isAgentMessage = existing.isAgentMessage }
                    if item.senderThreadId == nil { item.senderThreadId = existing.senderThreadId }
                    if item.senderThreadTitle == nil { item.senderThreadTitle = existing.senderThreadTitle }
                }
                guard existing != item else { return }
                let previousOrdinal = existing.ordinal
                if let ord = ordinal, ord != previousOrdinal {
                    // 移位只发布一次完整变更，避免为中间状态重建分组。
                    var reordered = timeline
                    reordered.remove(at: idx)
                    if let insertIdx = reordered.firstIndex(where: { ($0.ordinal ?? Int.max) > ord }) {
                        reordered.insert(item, at: insertIdx)
                    } else {
                        reordered.append(item)
                    }
                    timeline = reordered
                } else if existing.role == item.role,
                          existing.itemKind == item.itemKind,
                          existing.phase == item.phase,
                          existing.delivery == item.delivery,
                          existing.toolCall == nil,
                          item.toolCall == nil {
                    replaceTimelineItem(at: idx, scroll: true) { $0 = item }
                } else {
                    replaceTimelineItem(at: idx) { $0 = item }
                }
            } else if let ord = ordinal, let last = timeline.last,
                      (last.ordinal ?? Int.max) > ord,
                      let insertIdx = timeline.firstIndex(where: { ($0.ordinal ?? Int.max) > ord }) {
                timeline.insert(item, at: insertIdx)
            } else {
                appendTimelineItem(item)
            }
            if item.isPrimaryAssistantText {
                activeSession?.preview = String(item.text.prefix(100))
            }
        case "approval_request":
            guard let req = payload["request"]?.decode(as: CodeApprovalRequest.self) else { return }
            if !pendingApprovals.contains(where: { $0.id == req.id }) {
                pendingApprovals.append(req)
            }
            activeSession?.awaitingApproval = true
        case "queue_changed":
            if let queue = evt.queuedRuns ?? payload["queue"]?.decode(as: [CodeQueuedRun].self), queuedRuns != queue {
                queuedRuns = queue
            }
        case "approval_resolved":
            if let rid = payload["requestId"]?.stringValue {
                pendingApprovals.removeAll { $0.id == rid }
            }
            activeSession?.awaitingApproval = !pendingApprovals.isEmpty
        case "config_changed":
            serverConfigurationRevision &+= 1
            applyThreadConfiguration(
                CodeAppliedThreadConfiguration(
                    instanceID: payload["instanceId"]?.stringValue, model: payload["model"]?.stringValue,
                    thinkingLevel: payload["thinkingLevel"]?.stringValue,
                    modelOptions: payload["modelOptions"]?.objectValue,
                    title: payload["title"]?.stringValue
                ), hasModel: payload["model"] != nil,
                runtimeMode: payload["runtimeMode"]?.stringValue,
                interactionMode: payload["interactionMode"]?.stringValue
            )
        case "timeline_sync":
            timelineSyncGeneration &+= 1
            let snapshot = evt.timelineSnapshot
            let syncedSession = snapshot?.session ?? payload["session"]?.decode(as: CodeSessionSummary.self)
            if let syncedSession {
                serverConfigurationRevision &+= 1
                activeSession = syncedSession
            }
            let syncedHasMore = snapshot?.hasMoreHistory ?? payload["hasMoreHistory"]?.boolValue
            if let queued = snapshot?.queuedRuns, queuedRuns != queued { queuedRuns = queued }
            if let approvals = snapshot?.approvals ?? payload["approvals"]?.decode(as: [CodeApprovalRequest].self) {
                pendingApprovals = approvals
                activeSession?.awaitingApproval = !approvals.isEmpty
            }
            if let snapshotItems = snapshot?.timeline ?? payload["timeline"]?.decode(as: [CodeTimelineItem].self) {
                let items = T3HistoryMerge.preservingCachedPrefix(
                    in: timeline, snapshot: snapshotItems, hasMore: syncedHasMore ?? hasMoreHistory
                )
                if timeline != items {
                    let sid = activeSession?.id ?? syncedSession?.id
                    let fileRoot = activeSession?.cwd ?? syncedSession?.cwd
                    let gen = sessionLoadGeneration
                    let sessionSnapshot = syncedSession ?? activeSession
                    let groups = await Task.detached(priority: .userInitiated) {
                        Self.buildAndPrewarmGroups(items: items, fileRoot: fileRoot, prewarmTailGroups: 8)
                    }.value
                    // The serial event loop awaits the snapshot before applying later deltas.
                    guard !Task.isCancelled, sessionLoadGeneration == gen, activeSession?.id == sid else { return }
                    setTimeline(items, prebuiltGroups: groups)
                    if let syncedHasMore { hasMoreHistory = syncedHasMore }
                    if let sid {
                        storeInRAMCache(id: sid, items: items, groups: groups, hasMore: hasMoreHistory)
                        persistSessionRecord(id: sid, session: sessionSnapshot, timeline: items, hasMore: hasMoreHistory)
                    }
                } else if let syncedHasMore {
                    hasMoreHistory = syncedHasMore
                }
            } else if let syncedHasMore {
                hasMoreHistory = syncedHasMore
            }
            if let seq = evt.seq { latestSeq = max(latestSeq, seq) }
        case "notice":
            if let msg = payload["message"]?.stringValue, !msg.isEmpty {
                let itemID = "notice-\(evt.seq ?? Int.random(in: 1...9999))"
                guard !timeline.contains(where: { $0.id == itemID }) else { return }
                appendTimelineItem(
                    CodeTimelineItem(
                        id: itemID,
                        role: "notice",
                        text: msg,
                        thinking: "",
                        model: nil,
                        durationMs: nil,
                        tokensBefore: nil,
                        sourceClient: evt.sourceClient ?? "pi",
                        timestamp: evt.timestamp ?? "",
                        toolCall: nil
                    )
                )
            }
        default:
            break
        }
    }

    private func enqueueDelta(messageId: String, text: String = "", thinking: String = "", timestamp: String?) {
        if pendingTextDeltas[messageId] == nil && pendingThinkingDeltas[messageId] == nil {
            guard !text.isEmpty || !thinking.isEmpty else { return }
            pendingDeltaOrder.append(messageId)
        }
        if let timestamp, pendingDeltaTimestamps[messageId] == nil {
            pendingDeltaTimestamps[messageId] = timestamp
        }
        if !text.isEmpty {
            pendingTextDeltas[messageId, default: ""] += text
        }
        if !thinking.isEmpty {
            pendingThinkingDeltas[messageId, default: ""] += thinking
        }
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            self?.flushPendingDeltas()
        }
    }

    private func flushPendingDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard !pendingDeltaOrder.isEmpty else { return }
        let order = pendingDeltaOrder
        let texts = pendingTextDeltas
        let thinkings = pendingThinkingDeltas
        let timestamps = pendingDeltaTimestamps
        pendingDeltaOrder.removeAll(keepingCapacity: true)
        pendingTextDeltas.removeAll(keepingCapacity: true)
        pendingThinkingDeltas.removeAll(keepingCapacity: true)
        pendingDeltaTimestamps.removeAll(keepingCapacity: true)

        if order.count == 1, let mid = order.first {
            ensureAssistantItem(id: mid, timestamp: timestamps[mid])
            if let idx = timelineOffset(for: mid) {
                replaceTimelineItem(at: idx, scroll: true) {
                    $0.thinking += thinkings[mid] ?? ""
                    $0.text += texts[mid] ?? ""
                }
            }
            return
        }

        // More than one item changed in the same flush (for example reasoning
        // plus answer text). Publish one coherent snapshot instead of N.
        var items = timeline
        var groups = timelineGroups
        var index = timelineGroupIndex
        let tailStart = items.count - (groups.last?.items.count ?? 0)
        for mid in order {
            let text = texts[mid] ?? "", thinking = thinkings[mid] ?? ""
            if let offset = index.offset(for: mid), items.indices.contains(offset), items[offset].id == mid {
                if offset < tailStart { searchHistoryRevision &+= 1 }
                items[offset].text += text
                items[offset].thinking += thinking
                if !index.replace(items[offset], at: offset, groups: &groups) {
                    searchHistoryRevision &+= 1
                    groups = CodeTimelineGroup.build(from: items)
                    index = CodeTimelineGroupIndex(groups: groups)
                }
            } else {
                let item = assistantPlaceholder(id: mid, timestamp: timestamps[mid], text: text, thinking: thinking)
                index.append(item, at: items.count, groups: &groups)
                items.append(item)
            }
        }
        suppressTimelineGroupRebuild = true
        timeline = items
        suppressTimelineGroupRebuild = false
        timelineGroupIndex = index
        timelineGroups = groups
        streamScrollTick &+= 1
    }

    private func timelineOffset(for id: String) -> Int? {
        if let offset = timelineGroupIndex.offset(for: id),
           timeline.indices.contains(offset), timeline[offset].id == id {
            return offset
        }
        return nil
    }

    private func appendTimelineItem(_ item: CodeTimelineItem) {
        let offset = timeline.count
        suppressTimelineGroupRebuild = true
        timeline.append(item)
        suppressTimelineGroupRebuild = false
        timelineGroupIndex.append(item, at: offset, groups: &timelineGroups)
    }

    private func replaceTimelineItem(
        at idx: Int, scroll: Bool = false, mutate: (inout CodeTimelineItem) -> Void
    ) {
        suppressTimelineGroupRebuild = true
        mutate(&timeline[idx])
        suppressTimelineGroupRebuild = false
        if !timelineGroupIndex.replace(timeline[idx], at: idx, groups: &timelineGroups) {
            searchHistoryRevision &+= 1
            timelineGroups = CodeTimelineGroup.build(from: timeline)
            timelineGroupIndex = CodeTimelineGroupIndex(groups: timelineGroups)
        } else if idx < timeline.count - (timelineGroups.last?.items.count ?? 0) {
            searchHistoryRevision &+= 1
        }
        if scroll { streamScrollTick &+= 1 }
    }

    private func assistantPlaceholder(
        id: String, timestamp: String?, text: String = "", thinking: String = ""
    ) -> CodeTimelineItem {
        CodeTimelineItem(id: id, role: "assistant", text: text, thinking: thinking,
                         model: activeSession?.model, durationMs: nil, tokensBefore: nil,
                         sourceClient: activeSession?.engine ?? "pi", timestamp: timestamp ?? "", toolCall: nil)
    }

    private func ensureAssistantItem(id: String, timestamp: String?) {
        guard timelineOffset(for: id) == nil else { return }
        appendTimelineItem(assistantPlaceholder(id: id, timestamp: timestamp))
    }
}

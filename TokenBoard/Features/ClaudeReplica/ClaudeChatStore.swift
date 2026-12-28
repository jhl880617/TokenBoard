import Foundation
import Network
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
final class ClaudeChatStore {
    var mode: ClaudeReplicaMode = .chat
    var returnPage: ClaudeReplicaMode?
    private(set) var conversationVisit = 0
    private(set) var welcomeVisit = 0
    private(set) var projects: [ClaudeChatProject] = []
    var sessions: [ClaudeChatSession] = []
    var activeSessionId: String?
    var activeSessionTitle: String?
    var messages: [ClaudeChatMessage] = []
    var isIncognito: Bool = false
    var isStreaming: Bool = false
    var isSidebarOpen: Bool = false
    var isSettingsPresented: Bool = false {
        didSet {
            guard oldValue != isSettingsPresented else { return }
            onSettingsVisibilityChanged()
        }
    }
    private(set) var showsSessionSkeleton = false
    private(set) var sessionListError: String?
    var isLoadingSessions: Bool = false
    var isLoadingMessages: Bool = false
    var errorBanner: String?
    private(set) var messageLoadError: String?
    var sessionActionError: String?
    private(set) var personalProfile = ClaudePersonalProfile()
    private(set) var hasLoadedProfile = false
    @ObservationIgnored private var profileLoad: Task<Void, Error>?
    @ObservationIgnored private var gatewayProfile: ClaudePersonalProfile?
    private(set) var failedEditID: String?
    private var drafts: [DraftScope: String] = [:]
    var draft: String {
        get { drafts[draftScope] ?? "" }
        set { drafts[draftScope] = newValue.isEmpty ? nil : newValue }
    }
    var sessionToRename: ClaudeChatSession?
    var sessionToDelete: ClaudeChatSession?
    var renameDraft = ""
    var projectEditor: ClaudeProjectEditorRequest?
    var projectToDelete: ClaudeChatProject?
    private var sessionOptions: [String: ClaudeSessionOptions] = [:]
    private var newChatProjectID: String?

    // 设置页通道检测与历史同步状态
    var channelMode: ChatChannelMode = DirectChatSettings.channelMode
    var isDirectMode: Bool { channelMode == .direct }
    var healthStatus: ClaudeHealthStatus?
    var healthCheckInFlight: Bool = false
    var healthError: String?
    private(set) var isNetworkReachable = true
    private(set) var lastHealthCheckAt: Date?
    var isReconnecting = false
    var lastSyncedAt: Date?
    var thinkingEffort: ClaudeThinkingEffort = ClaudeThinkingEffort.loadSaved() {
        didSet { thinkingEffort.save() }
    }
    var waitingForInitialSessions: Bool {
        (isRestoringCache || isLoadingSessions) && lastSyncedAt == nil && sessions.isEmpty
    }

    private enum CacheState { case restoring, ready, unavailable }
    private var cacheState: CacheState = .restoring
    var isRestoringCache: Bool { cacheState == .restoring }
    @ObservationIgnored private var cacheLoadTask: Task<Void, Never>?
    @ObservationIgnored private var hasDeferredSave = false
    @ObservationIgnored private var sessionListRevision = 0

    #if DEBUG
    var forceExpandedComposerForDebug: Bool = false
    var isDebugProofMode: Bool = false
    #endif

    @ObservationIgnored private var messagesCache: [String: [ClaudeChatMessage]] = [:]
    @ObservationIgnored private var activeStreamTask: Task<Void, Never>?
    @ObservationIgnored private var messagesLoadTask: Task<Void, Never>?
    @ObservationIgnored private let historyLoader = ChatHistoryLoader()
    @ObservationIgnored private var activeReplyID: String?
    /// 流式输出增量缓冲（35ms 合并一次写入，减少高频 token 造成的界面重排卡顿）。
    @ObservationIgnored private var pendingDeltaAssistantID: String?
    @ObservationIgnored private var pendingDeltaText: String = ""
    @ObservationIgnored private var pendingDeltaThinking: String = ""
    @ObservationIgnored private var deltaFlushTask: Task<Void, Never>?
    @ObservationIgnored private var activeRunID: String?
    @ObservationIgnored private var submissionTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var lastEventSeq: Int = 0
    @ObservationIgnored private var activeRunIncognito: Bool = false
    @ObservationIgnored private var messagesBeforeUnconfirmedEdit: [ClaudeChatMessage]?
    @ObservationIgnored private var messagesBeforeRetry: [ClaudeChatMessage]?
    private var pendingFirstSessionIds = Set<String>()
    private var missingAttachmentSessionID: String?
    private var pendingSessionDeletes = Set<String>()
    @ObservationIgnored private var confirmedSessionDeletes = Set<String>()
    @ObservationIgnored private var thinkingStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var didSyncOnAppear = false
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var healthMonitorTask: Task<Void, Never>?
    @ObservationIgnored private var healthCheckRevision = 0
    @ObservationIgnored private var isForegroundActive = true
    @ObservationIgnored private var isResyncingForeground = false
    @ObservationIgnored private var hasStartedRealtimeMonitoring = false
    @ObservationIgnored private var wasInBackground = false

    private enum DraftScope: Hashable {
        case session(String)
        case newChat(projectID: String?)
        case incognito
    }

    private var draftScope: DraftScope {
        if isIncognito { return .incognito }
        if let activeSessionId { return .session(activeSessionId) }
        return .newChat(projectID: newChatProjectID)
    }

    init() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-incognito") {
            isIncognito = true
        }
        if args.contains("--claude-sidebar") {
            isSidebarOpen = true
        }
        if args.contains("--claude-ui-proof") {
            isDebugProofMode = true
            if sessions.isEmpty {
                sessions = ClaudeDemoFixtures.proofSessions
            }
        }
        if args.contains("--claude-focused") {
            forceExpandedComposerForDebug = true
        }
        if args.contains("--claude-settings") {
            isSettingsPresented = true
        }
        if args.contains("--claude-code") {
            mode = .code
        }
        if args.contains("--claude-projects") {
            mode = .projects
        }
        if args.contains("--claude-usage") {
            mode = .usage
        }
        if args.contains("--claude-demo-chat") {
            let session = ClaudeChatSession(id: "demo-chat", title: ClaudeDemoFixtures.demoConversationTitle)
            activeSessionId = session.id
            activeSessionTitle = session.title
            messages = ClaudeDemoFixtures.demoMessages
            if isDebugProofMode {
                upsertSession(session)
                messagesCache[session.id] = messages
            }
        }
        #endif
    }

    var isConfigured: Bool {
        isDirectMode ? DirectChatSettings.isConfigured : ClaudeChatClient.isConfigured
    }

    func loadProfile() async throws {
        guard !hasLoadedProfile else { return }
        if let profileLoad { return try await profileLoad.value }
        let requestedMode = channelMode
        let task = Task {
            let profile: ClaudePersonalProfile
            if requestedMode == .direct {
                let local = await Task.detached(priority: .userInitiated) {
                    DirectChatSettings.loadLocalProfile()
                }.value
                profile = ClaudePersonalProfile(
                    fullName: local.fullName,
                    nickname: local.nickname,
                    instructions: local.instructions,
                    avatar: local.avatar
                )
            } else {
                profile = try await ClaudeChatClient.personalProfile()
            }
            guard !Task.isCancelled, requestedMode == channelMode, !hasLoadedProfile else { return }
            personalProfile = profile
            hasLoadedProfile = true
            if !isDirectMode {
                gatewayProfile = profile
                persistCache()
            }
        }
        profileLoad = task
        defer { if !task.isCancelled { profileLoad = nil } }
        try await task.value
    }

    func saveProfile(_ profile: ClaudePersonalProfile) async throws {
        if isDirectMode {
            let cleaned = profile.cleaned
            try DirectChatSettings.saveLocalProfile(DirectPersonalProfileData(
                fullName: cleaned.fullName,
                nickname: cleaned.nickname,
                instructions: cleaned.instructions,
                avatar: cleaned.avatar
            ))
            personalProfile = cleaned
            hasLoadedProfile = true
            return
        }
        let saved = try await ClaudeChatClient.personalProfile(saving: profile)
        gatewayProfile = saved
        if !isDirectMode {
            personalProfile = saved
            hasLoadedProfile = true
        }
        persistCache()
    }

    /// 输入框模型胶囊的短名称（直连读取已配置模型，网关读取健康检查模型）。
    var modelDisplayName: String {
        let raw: String
        if isDirectMode {
            let configuredModel = DirectChatSettings.model.trimmingCharacters(in: .whitespacesAndNewlines)
            raw = (healthStatus?.model?.isEmpty == false ? healthStatus?.model : nil) ?? configuredModel
            if raw.isEmpty { return "直连 API" }
        } else {
            let selected = ChatGatewayModelSettings.model
            if !selected.isEmpty {
                raw = selected
            } else if let hm = healthStatus?.model, !hm.isEmpty {
                raw = hm
            } else {
                return "默认模型"
            }
        }
        let tail = raw.split(separator: "/").last.map(String.init) ?? raw
        return tail
            .split(separator: "-")
            .map { part -> String in
                guard let first = part.first else { return String(part) }
                return first.uppercased() + part.dropFirst()
            }
            .joined(separator: " ")
    }

    var cachedMessageCount: Int {
        messagesCache.values.reduce(0) { $0 + $1.count }
    }

    var activeSession: ClaudeChatSession? {
        sessions.first { $0.id == activeSessionId }
    }

    var latestContextTokens: Int? {
        messages.reversed().first(where: { $0.role == .assistant && ($0.details.contextTokens ?? 0) > 0 })?.details.contextTokens
    }

    var latestContextWindow: Int? {
        messages.reversed().first(where: { $0.role == .assistant && ($0.details.contextTokens ?? 0) > 0 })?.details.contextWindow
    }

    func displayTitle(for session: ClaudeChatSession) -> String {
        let options = sessionOptions[session.id]
        if let title = options?.title { return title }
        if let generated = options?.generatedTitle, generated.previousTitle == session.title {
            return generated.title
        }
        return session.title
    }

    func isPinned(_ session: ClaudeChatSession) -> Bool {
        sessionOptions[session.id]?.isPinned == true
    }

    func isArchived(_ session: ClaudeChatSession) -> Bool {
        sessionOptions[session.id]?.archived == true
    }

    func setArchived(_ archived: Bool, sessionIDs: Set<String>) {
        for session in sessions where sessionIDs.contains(session.id) {
            sessionOptions[session.id, default: ClaudeSessionOptions()].archived = archived
        }
        persistCache()
    }

    func projectID(for session: ClaudeChatSession) -> String? {
        sessionOptions[session.id]?.projectID
    }

    func assign(_ session: ClaudeChatSession, to projectID: String?) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        sessionOptions[session.id, default: ClaudeSessionOptions()].projectID = projectID
        if activeSessionId == session.id {
            newChatProjectID = projectID
        }
        persistCache()
    }

    func saveProject(title: String, description: String, colorKey: String? = nil, id: String? = nil) -> ClaudeChatProject? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = description.isEmpty ? nil : description
        if let id {
            guard let index = projects.firstIndex(where: { $0.id == id }) else { return nil }
            projects[index].title = title
            projects[index].description = details
            if let colorKey {
                projects[index].colorKey = colorKey
            }
            projects[index].updatedAt = .now
            persistCache()
            return projects[index]
        }
        let project = ClaudeChatProject(
            id: UUID().uuidString,
            title: title,
            updatedAt: .now,
            description: details,
            colorKey: colorKey
        )
        projects.insert(project, at: 0)
        persistCache()
        return project
    }

    func updateProjectInstructions(_ projectID: String, instructions: String) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let trimmed = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        projects[index].instructions = trimmed.isEmpty ? nil : trimmed
        projects[index].updatedAt = .now
        persistCache()
    }

    func addProjectFile(_ projectID: String, name: String, content: String) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let file = ClaudeProjectFile(
            id: UUID().uuidString,
            name: cleanName.isEmpty ? "参考文件.txt" : cleanName,
            content: content,
            addedAt: .now
        )
        var list = projects[index].files ?? []
        list.insert(file, at: 0)
        projects[index].files = list
        projects[index].updatedAt = .now
        persistCache()
    }

    func removeProjectFile(_ projectID: String, fileID: String) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var list = projects[index].files ?? []
        list.removeAll { $0.id == fileID }
        projects[index].files = list.isEmpty ? nil : list
        projects[index].updatedAt = .now
        persistCache()
    }

    func addProjectMemory(_ projectID: String, text: String) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var list = projects[index].memories ?? []
        list.insert(trimmed, at: 0)
        projects[index].memories = list
        projects[index].updatedAt = .now
        persistCache()
    }

    func removeProjectMemory(_ projectID: String, at memoryIndex: Int) {
        guard let index = projects.firstIndex(where: { $0.id == projectID }) else { return }
        var list = projects[index].memories ?? []
        guard list.indices.contains(memoryIndex) else { return }
        list.remove(at: memoryIndex)
        projects[index].memories = list.isEmpty ? nil : list
        projects[index].updatedAt = .now
        persistCache()
    }

    func toggleProjectPin(_ id: String) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[index].isPinned.toggle()
        persistCache()
    }

    func toggleProjectArchive(_ id: String) {
        guard let index = projects.firstIndex(where: { $0.id == id }) else { return }
        projects[index].isArchived.toggle()
        persistCache()
    }

    func deleteProject(_ id: String) {
        projects.removeAll { $0.id == id }
        for key in Array(sessionOptions.keys) where sessionOptions[key]?.projectID == id {
            sessionOptions[key]?.projectID = nil
        }
        if newChatProjectID == id { newChatProjectID = nil }
        persistCache()
    }

    func togglePin(_ session: ClaudeChatSession) {
        guard sessions.contains(where: { $0.id == session.id }) else { return }
        sessionOptions[session.id, default: ClaudeSessionOptions()].isPinned.toggle()
        persistCache()
    }

    func renameSession(_ session: ClaudeChatSession) {
        let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, sessions.contains(where: { $0.id == session.id }) else { return }
        sessionOptions[session.id, default: ClaudeSessionOptions()].title = title
        if activeSessionId == session.id {
            activeSessionTitle = title
        }
        persistCache()
        if !isDirectMode && !session.id.hasPrefix("direct-") && ClaudeChatClient.isConfigured {
            Task { [weak self] in
                _ = try? await ClaudeChatClient.persistGeneratedTitle(
                    ClaudeGeneratedTitle(title: title, previousTitle: session.title),
                    sessionID: session.id
                )
                await self?.refreshSessions(silent: true)
            }
        }
    }

    func cachedPreview(for session: ClaudeChatSession) -> [ClaudeChatMessage] {
        let history = activeSessionId == session.id ? messages : messagesCache[session.id] ?? []
        return Array(history.suffix(2))
    }

    func loadPreview(for session: ClaudeChatSession) async -> [ClaudeChatMessage] {
        if isDirectMode || session.id.hasPrefix("direct-") {
            return cachedPreview(for: session)
        }
        guard isConfigured else { return [] }
        #if DEBUG
        if isDebugProofMode && session.id.hasPrefix("demo-") { return [] }
        #endif
        guard let (_, history, _) = try? await ClaudeChatClient.getSession(id: session.id) else { return [] }
        return Array(history.suffix(2))
    }

    /// 本地历史和新对话可以并行。恢复只合并持久化数据，不移动当前会话或改动输入框。
    private func restoreCacheIfNeeded() async {
        guard cacheState != .ready else { return }
        if let cacheLoadTask { return await cacheLoadTask.value }
        cacheState = .restoring
        let task = Task {
            let loadingDelay = Task {
                try await Task.sleep(for: .milliseconds(350))
                showsSessionSkeleton = waitingForInitialSessions
            }
            defer {
                loadingDelay.cancel()
                showsSessionSkeleton = false
                cacheLoadTask = nil
            }
            do {
                var cached = try await ClaudeChatLocalCache.load()
                cached.mergeNewer(cachePayload)
                lastSyncedAt = cached.sessionListSyncedAt
                sessions = cached.sessions
                messagesCache = cached.messagesBySession
                sessionOptions = cached.sessionOptions ?? [:]
                projects = cached.projects ?? []
                pendingFirstSessionIds = cached.pendingFirstSessionIds ?? []
                gatewayProfile = cached.personalProfile
                if !isDirectMode, !hasLoadedProfile, let gatewayProfile {
                    personalProfile = gatewayProfile
                }
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--claude-project-detail"), let id = projects.first?.id {
                    mode = .project(id, fromList: true)
                }
                #endif
                cacheState = .ready
                sessionListError = nil
                if hasDeferredSave {
                    hasDeferredSave = false
                    persistCache()
                }
            } catch {
                cacheState = .unavailable
                sessionListError = "暂时无法读取本地历史，请重试。恢复前的新消息仅保留在内存中。"
            }
        }
        cacheLoadTask = task
        await task.value
    }

    func bootstrap() {
        startRealtimeMonitoring()
        guard !didSyncOnAppear else { return }
        didSyncOnAppear = true
        Task { await restoreCacheIfNeeded() }

        Task {
            if isConfigured {
                await resyncForegroundState()
                await checkHealth(force: false, silent: false)
            }
        }
        if isDirectMode || isConfigured {
            Task { try? await loadProfile() }
        }
    }

    func startRealtimeMonitoring() {
        guard !hasStartedRealtimeMonitoring else { return }
        hasStartedRealtimeMonitoring = true

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let reachable = (path.status == .satisfied)
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange(reachable: reachable)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.tokenboard.chat.network-monitor", qos: .utility))
        pathMonitor = monitor
        restartHealthPolling()
    }

    private func handleNetworkPathChange(reachable: Bool) {
        let changed = isNetworkReachable != reachable
        isNetworkReachable = reachable
        if !reachable {
            healthStatus = nil
            healthError = "当前无网络连接"
        } else if changed || healthStatus == nil {
            Task {
                if changed && isForegroundActive && isConfigured {
                    await resyncForegroundState()
                }
                await checkHealth(force: false, silent: healthStatus != nil)
            }
        }
    }

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForegroundActive = true
            if cacheState == .unavailable { Task { await restoreCacheIfNeeded() } }
            startRealtimeMonitoring()
            restartHealthPolling()
            if wasInBackground {
                wasInBackground = false
                if mode == .chat && !isStreaming && activeRunID == nil
                    && draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && (activeSessionId != nil || !messages.isEmpty) {
                    startNewChat(incognito: false)
                }
            }
            if isConfigured {
                Task {
                    await resyncForegroundState()
                    await checkHealth(force: false, silent: healthStatus != nil)
                }
            }
        case .inactive, .background:
            isForegroundActive = false
            if phase == .background {
                wasInBackground = true
            }
            healthMonitorTask?.cancel()
            healthMonitorTask = nil
            if phase == .background && (activeRunID != nil || activeStreamTask == nil) {
                detachStream(restorePending: false, clearRunTracking: false)
            }
        @unknown default:
            break
        }
    }

    private func resyncForegroundState() async {
        guard !isDirectMode, !isResyncingForeground else { return }
        isResyncingForeground = true
        defer { isResyncingForeground = false }
        async let refreshed: Void = refreshSessions(silent: true)
        if !isIncognito, let sid = activeSessionId, activeStreamTask == nil {
            if let messagesLoadTask {
                await messagesLoadTask.value
            } else {
                await syncActiveSessionFromServer(sid)
            }
        } else if isIncognito, let runId = activeRunID, activeStreamTask == nil,
                  let replyID = messages.last(where: { $0.role == .assistant })?.id {
            let prompt = messages.last(where: { $0.role == .user })?.content ?? ""
            let userID = messages.last(where: { $0.role == .user })?.id ?? UUID().uuidString
            attachRunStream(
                sessionId: nil,
                runId: runId,
                afterSeq: lastEventSeq,
                assistantId: replyID,
                userID: userID,
                incognito: true,
                prompt: prompt
            )
        }
        await refreshed
    }

    private func onSettingsVisibilityChanged() {
        restartHealthPolling()
        if isSettingsPresented && isConfigured {
            Task {
                await checkHealth(force: false, silent: healthStatus != nil)
            }
        }
    }

    private func restartHealthPolling() {
        healthMonitorTask?.cancel()
        guard isForegroundActive else {
            healthMonitorTask = nil
            return
        }
        let intervalSeconds = isSettingsPresented ? 8 : 30
        healthMonitorTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled, let self, self.isForegroundActive else { break }
                guard self.isConfigured, !self.isStreaming, !self.healthCheckInFlight, !self.isReconnecting else {
                    continue
                }
                await self.checkHealth(force: false, silent: true)
            }
        }
    }

    func startNewChat(incognito: Bool? = nil, returningTo page: ClaudeReplicaMode? = nil, inProject projectID: String? = nil) {
        detachStream(restorePending: true, clearRunTracking: true)
        cancelMessageLoad()
        drafts[.incognito] = nil
        if let incognito {
            isIncognito = incognito
        } else {
            isIncognito = false
        }
        activeSessionId = nil
        activeSessionTitle = nil
        messages = []
        errorBanner = nil
        returnPage = page
        welcomeVisit += 1
        newChatProjectID = projectID
        mode = .chat
        persistCache()
    }

    func toggleIncognito() {
        guard messages.isEmpty else { return }
        detachStream(restorePending: true, clearRunTracking: true)
        cancelMessageLoad()
        isIncognito.toggle()
        activeSessionId = nil
        activeSessionTitle = nil
        errorBanner = nil
    }

    func selectSession(_ session: ClaudeChatSession, returningTo page: ClaudeReplicaMode? = nil) {
        detachStream(restorePending: true, clearRunTracking: true)
        drafts[.incognito] = nil
        isIncognito = false
        returnPage = page
        newChatProjectID = projectID(for: session)
        mode = .chat
        conversationVisit += 1
        activeSessionId = session.id
        activeSessionTitle = session.title
        errorBanner = nil

        if let cached = messagesCache[session.id] {
            messages = cached
        } else {
            messages = []
        }
        persistCache()

        loadActiveSession(session.id)
    }

    func retryLoadingConversation() {
        guard let id = activeSessionId, !isLoadingMessages, !isStreaming else { return }
        loadActiveSession(id)
    }

    private func loadActiveSession(_ id: String) {
        cancelMessageLoad()
        #if DEBUG
        if isDebugProofMode && id.hasPrefix("demo-") { return }
        #endif
        if isDirectMode || id.hasPrefix("direct-") {
            messages = messagesCache[id] ?? []
            isLoadingMessages = false
            return
        }
        guard isConfigured else {
            messageLoadError = "请先配置 Chat 通道。"
            return
        }
        isLoadingMessages = messages.isEmpty
        messagesLoadTask = Task {
            defer {
                if !Task.isCancelled {
                    messagesLoadTask = nil
                    isLoadingMessages = false
                }
            }
            await syncActiveSessionFromServer(id, reportErrorOnEmpty: true)
        }
    }

    private func syncActiveSessionFromServer(_ id: String, reportErrorOnEmpty: Bool = false) async {
        guard activeSessionId == id, !isDirectMode, !id.hasPrefix("direct-") else { return }
        #if DEBUG
        if isDebugProofMode && id.hasPrefix("demo-") { return }
        #endif
        let result = await historyLoader.load { try await ClaudeChatClient.getSession(id: id) }
        guard let result, activeSessionId == id else { return }
        do {
            let (freshSession, freshMessages, activeRun) = try result.get()
            pendingFirstSessionIds.remove(id)
            activeSessionTitle = freshSession.title
            messageLoadError = nil
            errorBanner = nil
            var synced = freshMessages
            if let activeRun, activeRun.status == "running" {
                let targetId = activeRun.assistantMessageId ?? UUID().uuidString
                if let idx = synced.firstIndex(where: { $0.id == targetId || $0.remoteID == targetId }) {
                    synced[idx].content = activeRun.content ?? synced[idx].content
                    synced[idx].thinking = activeRun.thinking ?? synced[idx].thinking
                    if let d = activeRun.details { synced[idx].details = d }
                    synced[idx].isStreaming = true
                } else {
                    synced.append(ClaudeChatMessage(
                        id: targetId,
                        role: .assistant,
                        content: activeRun.content ?? "",
                        thinking: activeRun.thinking ?? "",
                        isStreaming: true,
                        details: activeRun.details ?? .init()
                    ))
                }
                messages = synced
                messagesCache[id] = synced
                upsertSession(freshSession)
                persistCache()
                let assistantLocalId = synced.last(where: { $0.role == .assistant })?.id ?? targetId
                let userID = synced.last(where: { $0.role == .user })?.id ?? UUID().uuidString
                let prompt = synced.last(where: { $0.role == .user })?.content ?? ""
                attachRunStream(
                    sessionId: id,
                    runId: activeRun.runId,
                    afterSeq: activeRun.latestSeq,
                    assistantId: assistantLocalId,
                    userID: userID,
                    incognito: false,
                    prompt: prompt
                )
            } else {
                messages = synced
                if let activeRun, activeRun.status == "error", let err = activeRun.error, !err.isEmpty {
                    errorBanner = err
                }
                isStreaming = false
                activeRunID = nil
                messagesCache[id] = synced
                upsertSession(freshSession)
                persistCache()
            }
        } catch ClaudeChatServiceError.sessionMissing where pendingFirstSessionIds.contains(id) {
            guard activeStreamTask == nil,
                  let pending = ChatChannelContinuation.pendingSubmission(messages) else { return }
            guard pending.user.resolvedAttachments.isEmpty else {
                missingAttachmentSessionID = id
                if draft.isEmpty { draft = pending.user.content }
                errorBanner = "网关未收到消息，原附件未保存在手机上，请重新选择附件后发送。"
                return
            }
            messages = pending.history
            sendPrompt(pending.user.content, userID: pending.user.id, restoringFirstSession: id)
        } catch ClaudeChatServiceError.httpStatus(404, _) where pendingFirstSessionIds.contains(id) {
            errorBanner = "当前网关版本无法确认首次发送结果。"
        } catch {
            if reportErrorOnEmpty || pendingFirstSessionIds.contains(id) {
                if messages.isEmpty {
                    messageLoadError = error.localizedDescription
                } else {
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func cancelMessageLoad() {
        missingAttachmentSessionID = nil
        historyLoader.invalidate()
        messagesLoadTask?.cancel()
        messagesLoadTask = nil
        isLoadingMessages = false
        messageLoadError = nil
    }

    func deleteSession(_ session: ClaudeChatSession) {
        #if DEBUG
        if isDebugProofMode && session.id.hasPrefix("demo-") {
            forgetSession(session.id)
            return
        }
        #endif
        if session.id.hasPrefix("direct-") {
            forgetSession(session.id)
            return
        }
        if isDirectMode {
            sessionActionError = "该会话来自 Mac 网关，请切回「Mac 网关」通道后再删除，以免下次同步恢复。"
            return
        }
        guard pendingSessionDeletes.insert(session.id).inserted else { return }
        Task {
            defer { pendingSessionDeletes.remove(session.id) }
            do {
                try await ClaudeChatClient.deleteSession(id: session.id)
                confirmedSessionDeletes.insert(session.id)
                forgetSession(session.id)
            } catch ClaudeChatServiceError.httpStatus(404, _) where pendingFirstSessionIds.contains(session.id) {
                forgetSession(session.id)
            } catch {
                sessionActionError = "无法删除会话。\(error.localizedDescription)"
            }
        }
    }

    private func forgetSession(_ id: String) {
        if activeSessionId == id {
            let source = returnPage
            startNewChat(incognito: false)
            if let source { mode = source }
        }
        sessions.removeAll { $0.id == id }
        pendingFirstSessionIds.remove(id)
        messagesCache.removeValue(forKey: id)
        drafts[.session(id)] = nil
        sessionOptions.removeValue(forKey: id)
        persistCache()
    }

    @discardableResult
    func clearAllHistory() async -> Bool {
        // 先恢复需要保留的项目和资料，避免迟到的本地结果重新填入已清空的会话。
        await restoreCacheIfNeeded()
        guard cacheState == .ready else {
            sessionActionError = "暂时无法读取项目和个人资料，为保留这些内容，未清空历史。请稍后重试。"
            return false
        }
        stopStreaming()
        cancelMessageLoad()
        if !isDirectMode && ClaudeChatClient.isConfigured {
            do {
                try await ClaudeChatClient.clearAllSessions()
            } catch {
                let message = "清空远端会话失败：\(error.localizedDescription)"
                sessionActionError = message
                errorBanner = message
                return false
            }
        }
        invalidateSessionList()
        sessions = []
        pendingFirstSessionIds.removeAll()
        messagesCache = [:]
        drafts = drafts.filter { $0.key == .incognito }
        sessionOptions = [:]
        if !isIncognito {
            activeSessionId = nil
            activeSessionTitle = nil
            messages = []
        }
        // 原子替换为仅保留项目和资料的快照，避免删除旧文件后退出丢失这些内容。
        persistCache(immediately: true)
        return true
    }

    /// 浏览页（最近会话 / 项目列表）手动下拉刷新：
    /// - 直连 API 模式：真实探测直连通道连通性与直连余额，不做空转。
    /// - Mac 网关模式：并行刷新远端会话列表并强制做一次通道健康检查。
    func refreshForPullToRefresh() async {
        if isDirectMode {
            await restoreCacheIfNeeded()
            async let healthTask: Void = checkHealth(force: true, silent: false)
            if DirectChatSettings.isConfigured {
                async let balanceTask: Void = DirectChatUsageStore.shared.refreshBalance(
                    config: DirectChatSettings.currentConfig,
                    remote: nil,
                    force: true
                )
                _ = await (healthTask, balanceTask)
            } else {
                await healthTask
            }
            return
        }
        async let sessionsTask: Void = refreshSessions(silent: false)
        async let healthTask: Void = checkHealth(force: true, silent: true)
        _ = await (sessionsTask, healthTask)
    }

    private func invalidateSessionList() {
        sessionListRevision &+= 1
        isLoadingSessions = false
        showsSessionSkeleton = false
    }

    func refreshSessions(silent: Bool = false) async {
        let revision = sessionListRevision
        await restoreCacheIfNeeded()
        guard !Task.isCancelled, revision == sessionListRevision, !isDirectMode else { return }
        guard ClaudeChatClient.isConfigured, !isLoadingSessions else { return }
        isLoadingSessions = true
        if cacheState == .ready { sessionListError = nil }
        let loadingDelay = Task {
            try await Task.sleep(for: .milliseconds(350))
            guard revision == sessionListRevision else { return }
            showsSessionSkeleton = waitingForInitialSessions
        }
        defer {
            loadingDelay.cancel()
            if revision == sessionListRevision {
                showsSessionSkeleton = false
                isLoadingSessions = false
            }
        }
        let pendingAtStart = pendingFirstSessionIds
        let knownAtStart = Set(sessions.map(\.id))
        do {
            let remote = try await ClaudeChatClient.listSessions()
            guard !Task.isCancelled, revision == sessionListRevision, !isDirectMode else { return }
            #if DEBUG
            if isDebugProofMode && remote.isEmpty {
                return
            }
            #endif
            let pending = pendingAtStart.union(pendingFirstSessionIds)
            let local = sessions.filter { pending.contains($0.id) || $0.id.hasPrefix("direct-") || !knownAtStart.contains($0.id) }
            let remoteIds = Set(remote.map(\.id))
            sessions = local.filter { !remoteIds.contains($0.id) }
                + remote.filter { !confirmedSessionDeletes.contains($0.id) }
            lastSyncedAt = Date()
            persistCache()
        } catch {
            guard !Task.isCancelled, revision == sessionListRevision, !isDirectMode else { return }
            if cacheState == .ready { sessionListError = error.localizedDescription }
            if !silent {
                errorBanner = error.localizedDescription
            }
            Task { await checkHealth(force: false, silent: true) }
        }
    }

    func checkHealth(force: Bool = false, silent: Bool = false) async {
        guard isConfigured else {
            healthStatus = nil
            healthError = isDirectMode ? "未配置直连 API" : "未配置数据连接"
            return
        }
        guard isNetworkReachable else {
            healthStatus = nil
            healthError = "当前无网络连接"
            return
        }
        if healthCheckInFlight && !force { return }
        // 切换通道或手动强刷后，旧响应不能改写当前模型、标题或加载状态。
        healthCheckRevision &+= 1
        let revision = healthCheckRevision
        healthCheckInFlight = !silent || healthStatus == nil
        defer {
            if revision == healthCheckRevision { healthCheckInFlight = false }
        }
        let result: Result<ClaudeHealthStatus, Error>
        if isDirectMode {
            result = await DirectChatClient.health().map {
                ClaudeHealthStatus(ok: $0.ok, model: $0.model, titleUpdates: $0.titleUpdates)
            }
        } else {
            result = await ClaudeChatClient.health(force: force)
        }
        guard revision == healthCheckRevision, !Task.isCancelled, isNetworkReachable else { return }
        switch result {
        case .success(let status):
            healthStatus = status
            healthError = status.ok ? nil : (isDirectMode ? "直连通道不可用" : "通道不可用")
            lastHealthCheckAt = Date()
            if !isDirectMode && status.titleUpdates {
                for (id, options) in sessionOptions {
                    guard revision == healthCheckRevision else { return }
                    guard let generated = options.generatedTitle else { continue }
                    await syncGeneratedTitle(generated, sessionID: id)
                }
            }
        case .failure(let error):
            healthStatus = nil
            healthError = error.localizedDescription
            lastHealthCheckAt = Date()
        }
    }

    func reloadChannelConfiguration(dashboardStore: DashboardStore? = nil) async {
        let previousMode = channelMode
        channelMode = DirectChatSettings.channelMode
        healthCheckRevision &+= 1
        healthCheckInFlight = false
        profileLoad?.cancel()
        profileLoad = nil
        invalidateSessionList()
        if channelMode != previousMode {
            personalProfile = isDirectMode ? ClaudePersonalProfile() : (gatewayProfile ?? ClaudePersonalProfile())
            detachStream(restorePending: true, clearRunTracking: true)
            cancelMessageLoad()
            if !isIncognito {
                activeSessionId = nil
                activeSessionTitle = nil
                messages = []
                errorBanner = nil
                persistCache()
            }
        }
        healthStatus = nil
        healthError = nil
        hasLoadedProfile = false
        if isDirectMode {
            try? await loadProfile()
            await checkHealth(force: true, silent: false)
        } else {
            await reconnect(dashboardStore: dashboardStore)
        }
    }

    func reconnect(dashboardStore: DashboardStore? = nil) async {
        guard !isReconnecting else { return }
        isReconnecting = true
        defer { isReconnecting = false }
        await checkHealth(force: true, silent: false)
        if isConfigured {
            if !isDirectMode {
                await refreshSessions(silent: true)
            }
            if !hasLoadedProfile {
                try? await loadProfile()
            }
        }
        if let dashboardStore {
            await dashboardStore.refresh()
        }
    }

    func canEdit(_ message: ClaudeChatMessage) -> Bool {
        message.role == .user && !isStreaming && canSubmit
            && (isIncognito || activeSessionId != nil)
    }

    var isChannelContinuation: Bool {
        ChatChannelContinuation.needsCopy(sessionID: activeSessionId, direct: isDirectMode, incognito: isIncognito)
    }

    var channelContinuationNotice: String {
        let project = newChatProjectID == nil ? "" : "项目资料仍会随请求发送。"
        return "发送后在\(channelMode.title)新建副本，原对话保留。最多复制最近 \(ChatChannelContinuation.limit) 条正文，不含旧附件和思考过程。\(project)"
    }

    var canSubmit: Bool {
        !isLoadingMessages && messageLoadError == nil
            && (!isChannelContinuation || !messages.isEmpty)
            && (activeSessionId.map { !pendingSessionDeletes.contains($0) } ?? true)
    }

    @discardableResult
    func sendMessage(
        id: String = UUID().uuidString,
        attachments: [ClaudeChatAttachment] = [],
        edit: (ClaudeChatMessage, String)? = nil
    ) -> Bool {
        let trimmed = (edit?.1 ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard (!trimmed.isEmpty || !attachments.isEmpty), !isStreaming, canSubmit else { return false }
        if !isChannelContinuation, let sid = activeSessionId, pendingFirstSessionIds.contains(sid) {
            if missingAttachmentSessionID == sid, edit == nil,
               let pending = ChatChannelContinuation.pendingSubmission(messages) {
                messages = pending.history
                draft = ""
                sendPrompt(trimmed, attachments: attachments, userID: id, restoringFirstSession: sid)
                return true
            }
            loadActiveSession(sid)
            return false
        }
        if let (original, _) = edit {
            guard canEdit(original), let index = messages.firstIndex(where: { $0.id == original.id }) else {
                return false
            }
            messagesBeforeUnconfirmedEdit = isIncognito || isChannelContinuation ? nil : messages
            messages.removeSubrange(index...)
        } else {
            draft = ""
        }
        ClaudeHaptics.impact()
        sendPrompt(trimmed, attachments: edit == nil ? attachments : [], userID: id, editingMessageID: edit?.0.serverID)
        return true
    }

    func regenerateLastResponse() {
        guard !isStreaming, canSubmit else { return }
        guard let lastUserIndex = messages.lastIndex(where: { $0.role == .user }) else { return }
        let original = messages[lastUserIndex]
        if !isChannelContinuation, let sid = activeSessionId, pendingFirstSessionIds.contains(sid) {
            loadActiveSession(sid)
            return
        }
        guard isIncognito || activeSessionId != nil else {
            errorBanner = "原消息尚未同步。"
            return
        }
        ClaudeHaptics.impact()
        let copying = isChannelContinuation
        if copying && original.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorBanner = "这条问题只有附件，请在新通道重新选择附件。"
            return
        }
        messagesBeforeRetry = copying ? nil : messages
        messages.removeSubrange(lastUserIndex...)
        sendPrompt(original.content, userID: copying ? UUID().uuidString : original.id,
                   retryMessageID: isIncognito || copying ? nil : original.serverID)
    }

    func stopStreaming() {
        let runToAbort = activeRunID
        let sessionToAbort = isIncognito ? nil : activeSessionId
        let wasStreaming = isStreaming
        detachStream(restorePending: true, clearRunTracking: true)
        if wasStreaming && !isDirectMode {
            Task {
                if let runToAbort {
                    await ClaudeChatClient.abortRun(id: runToAbort)
                } else if let sessionToAbort {
                    await ClaudeChatClient.abortSession(id: sessionToAbort)
                }
            }
        }
    }

    private func detachStream(restorePending: Bool, clearRunTracking: Bool) {
        flushPendingChatDeltas()
        activeStreamTask?.cancel()
        endSubmissionTask()
        activeStreamTask = nil
        activeReplyID = nil
        thinkingStartedAt = nil
        if clearRunTracking {
            activeRunID = nil
            lastEventSeq = 0
        }
        if restorePending {
            restoreUnconfirmedEdit()
            restoreUnconfirmedRetry()
        }
        if isStreaming {
            isStreaming = false
            if let idx = messages.indices.last, messages[idx].role == .assistant {
                messages[idx].isStreaming = false
                if !isIncognito, let sid = activeSessionId {
                    messagesCache[sid] = messages
                    persistCache()
                }
            }
        }
    }

    // MARK: - Private

    private func endSubmissionTask() {
        guard submissionTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(submissionTask)
        submissionTask = .invalid
    }

    private func sendPrompt(
        _ prompt: String,
        attachments: [ClaudeChatAttachment] = [],
        userID: String = UUID().uuidString,
        editingMessageID: String? = nil,
        retryMessageID: String? = nil,
        restoringFirstSession: String? = nil
    ) {
        // 普通发送、编辑和重新生成共用此入口，保留缓存秒开时立即发送的能力。
        cancelMessageLoad()
        errorBanner = nil
        failedEditID = nil

        let direct = isDirectMode
        let destination = ChatChannelContinuation(sessionID: activeSessionId, direct: direct,
                                                  incognito: isIncognito, restoring: restoringFirstSession)
        let copying = destination.isCopy
        if copying {
            messages = ChatChannelContinuation.copyText(messages)
        }
        let context = messages.suffix(ChatChannelContinuation.limit)
        let historyForRequest: [ClaudeChatClient.HistoryEntry]? = !direct && (isIncognito || copying || restoringFirstSession != nil)
            ? context.map { ClaudeChatClient.HistoryEntry(role: $0.role.rawValue, content: $0.content, id: isIncognito ? nil : $0.id) }
            : nil
        let directHistoryEntries = direct ? context.map { (role: $0.role.rawValue, content: $0.content) } : []

        let persistedAttachments = attachments.isEmpty ? nil : attachments.map(\.persistedCopy)
        let userMessage = ClaudeChatMessage(
            id: userID,
            role: .user,
            content: prompt,
            attachments: persistedAttachments
        )
        let assistantId = UUID().uuidString
        let assistantPlaceholder = ClaudeChatMessage(
            id: assistantId,
            role: .assistant,
            content: "",
            thinking: "",
            isStreaming: true
        )
        messages.append(userMessage)
        messages.append(assistantPlaceholder)
        isStreaming = true
        activeReplyID = assistantId
        activeRunID = nil
        lastEventSeq = 0
        activeRunIncognito = isIncognito
        thinkingStartedAt = nil

        let titleSeed = prompt.isEmpty ? (attachments.first?.name ?? "新对话") : prompt
        let targetSessionId = destination.existingID
        let firstSessionId = destination.newID
        if let firstSessionId {
            let title = String(titleSeed.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(24))
            let now = Date()
            activeSessionId = firstSessionId
            activeSessionTitle = title.isEmpty ? "新对话" : title
            if let newChatProjectID {
                sessionOptions[firstSessionId, default: ClaudeSessionOptions()].projectID = newChatProjectID
            }
            upsertSession(ClaudeChatSession(id: firstSessionId, title: activeSessionTitle ?? "新对话", createdAt: now, updatedAt: now))
            if !isDirectMode { pendingFirstSessionIds.insert(firstSessionId) }
        }
        if !isIncognito, let id = activeSessionId, messagesBeforeUnconfirmedEdit == nil && messagesBeforeRetry == nil {
            messagesCache[id] = messages
            persistCache()
        }
        let incognitoFlag = isIncognito
        let selectedThinking = thinkingEffort.rawValue
        let webSearchEnabled = UserDefaults.standard.object(forKey: ClaudeFeaturePreference.webSearchKey) as? Bool ?? true
        let toolAccessRaw = UserDefaults.standard.string(forKey: ClaudeFeaturePreference.toolAccessModeKey) ?? ClaudeToolAccessMode.auto.rawValue
        let toolAccessMode = (ClaudeToolAccessMode(rawValue: toolAccessRaw) ?? .auto).apiValue
        let currentProjectID = incognitoFlag ? nil : (activeSessionId.flatMap { sessionOptions[$0]?.projectID } ?? newChatProjectID)
        let projectInstructions = currentProjectID.flatMap { pid in
            projects.first(where: { $0.id == pid })?.combinedPromptContext
        }

        submissionTask = UIApplication.shared.beginBackgroundTask(withName: "Chat submission") { [weak self] in
            Task { @MainActor in
                if self?.activeReplyID == assistantId { self?.endSubmissionTask() }
            }
        }
        activeStreamTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.activeReplyID == assistantId else { return }
            do {
                if direct {
                    if !self.hasLoadedProfile {
                        try? await self.loadProfile()
                    }
                    guard !Task.isCancelled, self.activeReplyID == assistantId else { return }
                    let resolvedSID = targetSessionId ?? firstSessionId ?? "direct-\(UUID().uuidString.lowercased())"
                    let collapsed = titleSeed.split(whereSeparator: \.isNewline).joined(separator: " ")
                    let initialTitle = targetSessionId == nil
                        ? (collapsed.isEmpty ? "新对话" : String(collapsed.prefix(24)))
                        : (self.activeSessionTitle ?? "新对话")
                    var confirmedDirectSession = false
                    @MainActor func confirmDirectSessionIfNeeded() {
                        guard !confirmedDirectSession else { return }
                        confirmedDirectSession = true
                        self.handleSSEEvent(
                            .session(
                                sessionId: resolvedSID,
                                title: initialTitle,
                                incognito: incognitoFlag,
                                userMessageId: userID,
                                copiedMessageIds: nil
                            ),
                            assistantId: assistantId,
                            userID: userID,
                            incognito: incognitoFlag,
                            prompt: titleSeed,
                            requestedSessionID: targetSessionId
                        )
                    }
                    let directSystemPrompt = self.buildDirectSystemPrompt(projectInstructions: projectInstructions)
                    let directStream = DirectChatClient.streamCompletion(
                        history: directHistoryEntries,
                        userMessage: prompt,
                        attachments: attachments,
                        systemPrompt: directSystemPrompt,
                        thinking: selectedThinking,
                        webSearch: webSearchEnabled,
                        incognito: incognitoFlag
                    )
                    for try await parsed in directStream {
                        guard !Task.isCancelled, self.activeReplyID == assistantId else { return }
                        switch parsed {
                        case .thinking, .delta, .done:
                            confirmDirectSessionIfNeeded()
                        case .details:
                            break
                        }
                        let mapped = Self.mapDirectEvent(parsed, sessionID: resolvedSID, messageID: assistantId)
                        self.handleSSEEvent(
                            mapped,
                            assistantId: assistantId,
                            userID: userID,
                            incognito: incognitoFlag,
                            prompt: titleSeed,
                            requestedSessionID: targetSessionId
                        )
                    }
                    confirmDirectSessionIfNeeded()
                } else {
                    let startResult = try await ClaudeChatClient.startCompletion(
                        sessionId: targetSessionId,
                        newSessionId: firstSessionId,
                        message: prompt,
                        attachments: attachments,
                        history: historyForRequest,
                        incognito: incognitoFlag,
                        editingMessageId: incognitoFlag || copying ? nil : editingMessageID,
                        retryMessageId: retryMessageID,
                        thinking: selectedThinking,
                        webSearch: webSearchEnabled,
                        toolAccessMode: toolAccessMode,
                        projectInstructions: projectInstructions
                    )
                    guard !Task.isCancelled, self.activeReplyID == assistantId else { return }
                    self.endSubmissionTask()
                    switch startResult {
                    case .asyncRun(let started):
                        self.activeRunID = started.runId
                        self.lastEventSeq = max(0, started.afterSeq ?? 0)
                        if let amId = started.assistantMessageId,
                           let idx = self.messages.firstIndex(where: { $0.id == assistantId }) {
                            self.messages[idx].remoteID = amId
                        }
                        self.handleSSEEvent(
                            .session(
                                sessionId: started.sessionId,
                                title: started.title,
                                incognito: started.incognito,
                                userMessageId: started.userMessageId,
                                copiedMessageIds: started.copiedMessageIds
                            ),
                            assistantId: assistantId,
                            userID: userID,
                            incognito: incognitoFlag,
                            prompt: titleSeed,
                            requestedSessionID: targetSessionId
                        )
                        try await self.consumeEventStream(
                            sessionId: incognitoFlag ? nil : started.sessionId,
                            runId: started.runId,
                            afterSeq: self.lastEventSeq,
                            assistantId: assistantId,
                            userID: userID,
                            incognito: incognitoFlag,
                            prompt: titleSeed,
                            requestedSessionID: targetSessionId
                        )
                    case .legacyStream(let stream):
                        for try await event in stream {
                            guard !Task.isCancelled, self.activeReplyID == assistantId else { return }
                            self.handleSSEEvent(
                                event, assistantId: assistantId, userID: userID, incognito: incognitoFlag,
                                prompt: titleSeed, requestedSessionID: targetSessionId
                            )
                        }
                    }
                }
                self.finalizeAssistantMessage(assistantId: assistantId, incognito: incognitoFlag, userID: userID)
            } catch is CancellationError {
                if self.activeReplyID == assistantId { self.endSubmissionTask() }
                if self.isForegroundActive {
                    self.finalizeAssistantMessage(assistantId: assistantId, incognito: incognitoFlag, userID: userID)
                }
            } catch {
                if self.activeReplyID == assistantId { self.endSubmissionTask() }
                self.failAssistantMessage(assistantId: assistantId, userID: userID, errorText: error.localizedDescription)
            }
        }
    }

    private func attachRunStream(
        sessionId: String?,
        runId: String,
        afterSeq: Int,
        assistantId: String,
        userID: String,
        incognito: Bool,
        prompt: String
    ) {
        activeStreamTask?.cancel()
        if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
            messages[idx].isStreaming = true
        }
        isStreaming = true
        activeReplyID = assistantId
        activeRunID = runId
        lastEventSeq = afterSeq
        activeStreamTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.consumeEventStream(
                    sessionId: sessionId,
                    runId: runId,
                    afterSeq: afterSeq,
                    assistantId: assistantId,
                    userID: userID,
                    incognito: incognito,
                    prompt: prompt,
                    requestedSessionID: sessionId
                )
                self.finalizeAssistantMessage(assistantId: assistantId, incognito: incognito, userID: userID)
            } catch is CancellationError {
                if self.isForegroundActive {
                    self.finalizeAssistantMessage(assistantId: assistantId, incognito: incognito, userID: userID)
                }
            } catch {
                self.failAssistantMessage(assistantId: assistantId, userID: userID, errorText: error.localizedDescription)
            }
        }
    }

    private func consumeEventStream(
        sessionId: String?,
        runId: String,
        afterSeq: Int,
        assistantId: String,
        userID: String,
        incognito: Bool,
        prompt: String,
        requestedSessionID: String?
    ) async throws {
        var currentSeq = afterSeq
        var didAttemptResync = false
        while true {
            do {
                let stream = ClaudeChatClient.subscribeEvents(sessionId: sessionId, runId: runId, afterSeq: currentSeq)
                for try await packet in stream {
                    guard !Task.isCancelled, activeReplyID == assistantId else { return }
                    if let seq = packet.seq {
                        currentSeq = max(currentSeq, seq)
                        lastEventSeq = currentSeq
                    }
                    handleSSEEvent(
                        packet.event,
                        assistantId: assistantId,
                        userID: userID,
                        incognito: incognito,
                        prompt: prompt,
                        requestedSessionID: requestedSessionID
                    )
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if case ClaudeChatServiceError.httpStatus(404, _) = error,
                   !incognito,
                   let sid = sessionId ?? activeSessionId {
                    await syncActiveSessionFromServer(sid)
                    return
                }
                let isTransientNetwork = error is URLError
                guard isTransientNetwork, !didAttemptResync, isForegroundActive else {
                    throw error
                }
                didAttemptResync = true
                try await Task.sleep(for: .milliseconds(450))
            }
        }
    }

    private func handleSSEEvent(
        _ event: ClaudeSSEEvent,
        assistantId: String,
        userID: String,
        incognito: Bool,
        prompt: String,
        requestedSessionID: String?
    ) {
        switch event {
        case .session(let sid, let title, let isIncog, let userMessageId, let copiedMessageIds):
            if !incognito && !isIncog {
                messagesBeforeUnconfirmedEdit = nil
                if let copiedMessageIds {
                    for index in messages.indices {
                        if let id = copiedMessageIds[messages[index].serverID] {
                            messages[index].remoteID = id
                        }
                    }
                }
                if let index = messages.firstIndex(where: { $0.id == userID }) {
                    messages[index].remoteID = userMessageId
                }
                if let pending = activeSessionId, pendingFirstSessionIds.remove(pending) != nil {
                    if pending != sid {
                        sessions.removeAll { $0.id == pending }
                        messagesCache.removeValue(forKey: pending)
                    }
                }
                let pendingDraft = activeSessionId == nil ? draft : nil
                if pendingDraft != nil { draft = "" }
                activeSessionId = sid
                if let pendingDraft, !pendingDraft.isEmpty { draft = pendingDraft }
                activeSessionTitle = title
                let now = Date()
                let session = ClaudeChatSession(id: sid, title: title, createdAt: now, updatedAt: now)
                upsertSession(session)
                if requestedSessionID != sid && sessionOptions[sid]?.automaticTitlePending == nil {
                    sessionOptions[sid, default: ClaudeSessionOptions()].automaticTitlePending = true
                    sessionOptions[sid, default: ClaudeSessionOptions()].projectID = newChatProjectID
                }
                messagesCache[sid] = messages
                persistCache()
            } else {
                activeSessionTitle = "无痕模式"
            }
        case .thinking(let delta):
            if thinkingStartedAt == nil { thinkingStartedAt = ContinuousClock.now }
            enqueueChatDelta(assistantId: assistantId, thinking: delta)
        case .details(let details):
            flushPendingChatDeltas()
            if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
                var current = messages[idx].details
                current.summary = details.summary ?? current.summary
                if let incomingSources = details.sources, !incomingSources.isEmpty {
                    var merged = current.sources ?? []
                    var seen = Set(merged.map(\.url))
                    for src in incomingSources where seen.insert(src.url).inserted {
                        merged.append(src)
                    }
                    current.sources = merged
                }
                if let incomingQueries = details.searchQueries, !incomingQueries.isEmpty {
                    var merged = current.searchQueries ?? []
                    var seen = Set(merged)
                    for q in incomingQueries where seen.insert(q).inserted {
                        merged.append(q)
                    }
                    current.searchQueries = merged
                }
                current.thinkingSeconds = details.thinkingSeconds ?? current.thinkingSeconds
                current.contextTokens = details.contextTokens ?? current.contextTokens
                current.contextWindow = details.contextWindow ?? current.contextWindow
                messages[idx].details = current
            }
        case .delta(let delta):
            enqueueChatDelta(assistantId: assistantId, text: delta)
        case .done(let sid, let messageID):
            flushPendingChatDeltas()
            messagesBeforeRetry = nil
            activeRunID = nil
            if !incognito && !sid.isEmpty {
                if let index = messages.firstIndex(where: { $0.id == assistantId }) {
                    messages[index].remoteID = messageID
                }
                activeSessionId = sid
                if activeSessionTitle == nil {
                    activeSessionTitle = String(prompt.prefix(24))
                }
                if let message = messages.first(where: { $0.id == assistantId }),
                   message.errorMessage == nil, !message.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    startAutomaticTitle(sessionID: sid, question: prompt, reply: message.content)
                }
            }
        case .error(let msg):
            flushPendingChatDeltas()
            activeRunID = nil
            restoreUnconfirmedEdit(failedID: userID)
            restoreUnconfirmedRetry()
            if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
                messages[idx].errorMessage = msg
            }
            errorBanner = msg
        case .sync(let syncedSession, let syncedMessages):
            flushPendingChatDeltas()
            if !incognito {
                activeSessionTitle = syncedSession.title
                messages = syncedMessages
                messagesCache[syncedSession.id] = syncedMessages
                upsertSession(syncedSession)
                persistCache()
            }
        }
    }

    private func enqueueChatDelta(assistantId: String, text: String = "", thinking: String = "") {
        if pendingDeltaAssistantID != nil && pendingDeltaAssistantID != assistantId {
            flushPendingChatDeltas()
        }
        pendingDeltaAssistantID = assistantId
        if !text.isEmpty { pendingDeltaText += text }
        if !thinking.isEmpty { pendingDeltaThinking += thinking }
        // 首字到达立即落盘并触发轻触觉，消除 35ms 首字延迟。
        if !text.isEmpty,
           let idx = messages.firstIndex(where: { $0.id == assistantId }),
           messages[idx].content.isEmpty {
            flushPendingChatDeltas()
            return
        }
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(35))
            guard !Task.isCancelled else { return }
            self?.flushPendingChatDeltas()
        }
    }

    private func flushPendingChatDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard let assistantId = pendingDeltaAssistantID else { return }
        let textDelta = pendingDeltaText
        let thinkingDelta = pendingDeltaThinking
        pendingDeltaAssistantID = nil
        pendingDeltaText = ""
        pendingDeltaThinking = ""
        guard !textDelta.isEmpty || !thinkingDelta.isEmpty else { return }
        if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
            if !thinkingDelta.isEmpty {
                messages[idx].thinking += thinkingDelta
            }
            if !textDelta.isEmpty {
                let isFirstContentToken = messages[idx].content.isEmpty
                recordThinkingDuration(at: idx)
                messages[idx].content += textDelta
                if isFirstContentToken {
                    ClaudeHaptics.streamTick()
                }
            }
        }
    }

    private func finalizeAssistantMessage(assistantId: String, incognito: Bool, userID: String) {
        // 404 恢复后可能重新订阅同一条消息，旧订阅不能结束新订阅。
        guard !Task.isCancelled, activeReplyID == assistantId else { return }
        flushPendingChatDeltas()
        endSubmissionTask()
        restoreUnconfirmedEdit(failedID: userID)
        restoreUnconfirmedRetry()
        activeReplyID = nil
        isStreaming = false
        activeStreamTask = nil
        if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
            recordThinkingDuration(at: idx)
            messages[idx].isStreaming = false
            if !messages[idx].content.isEmpty && messages[idx].errorMessage == nil {
                ClaudeHaptics.streamTick()
            }
        }
        guard !incognito, let sid = activeSessionId else { return }
        messagesCache[sid] = messages
        if let existing = sessions.first(where: { $0.id == sid }) {
            var updated = existing
            updated.updatedAt = Date()
            upsertSession(updated)
        }
        persistCache()
        Task {
            await refreshSessions(silent: true)
        }
    }

    private func failAssistantMessage(assistantId: String, userID: String, errorText: String) {
        guard !Task.isCancelled, activeReplyID == assistantId else { return }
        flushPendingChatDeltas()
        restoreUnconfirmedEdit(failedID: userID)
        restoreUnconfirmedRetry()
        activeReplyID = nil
        isStreaming = false
        activeStreamTask = nil
        if let idx = messages.firstIndex(where: { $0.id == assistantId }) {
            messages[idx].isStreaming = false
            if messages[idx].content.isEmpty {
                messages[idx].errorMessage = errorText
            }
        }
        errorBanner = errorText
        if let sid = activeSessionId, !isIncognito {
            messagesCache[sid] = messages
            persistCache()
        }
        Task { await checkHealth(force: false, silent: true) }
    }

    private func restoreUnconfirmedEdit(failedID: String? = nil) {
        if let original = messagesBeforeUnconfirmedEdit {
            messages = original
            messagesBeforeUnconfirmedEdit = nil
            failedEditID = failedID
            if failedID != nil && errorBanner == nil {
                errorBanner = "消息编辑未提交。"
            }
        }
    }

    private func restoreUnconfirmedRetry() {
        if let original = messagesBeforeRetry {
            messages = original
            messagesBeforeRetry = nil
        }
    }

    private func recordThinkingDuration(at index: Int) {
        guard let started = thinkingStartedAt else { return }
        thinkingStartedAt = nil
        if messages[index].details.thinkingSeconds == nil {
            let elapsed = started.duration(to: .now).components.seconds
            messages[index].details.thinkingSeconds = max(1, Int(elapsed))
        }
    }

    private func startAutomaticTitle(sessionID: String, question: String, reply: String) {
        guard let session = sessions.first(where: { $0.id == sessionID }),
              sessionOptions[sessionID]?.automaticTitlePending == true else { return }
        sessionOptions[sessionID]?.automaticTitlePending = false
        persistCache()
        guard sessionOptions[sessionID]?.title == nil else { return }

        let direct = sessionID.hasPrefix("direct-")
        Task { [weak self] in
            guard let self, self.isDirectMode == direct else { return }
            let generatedTitle: String?
            if direct {
                generatedTitle = await DirectChatClient.generateTitle(question: question, reply: reply)
            } else {
                generatedTitle = try? await ClaudeChatClient.generateTitle(question: question, reply: reply)
            }
            guard let title = generatedTitle, self.sessions.contains(where: { $0.id == sessionID }),
                  self.sessionOptions[sessionID]?.title == nil else { return }
            let generated = ClaudeGeneratedTitle(title: title, previousTitle: session.title)
            self.sessionOptions[sessionID, default: ClaudeSessionOptions()].generatedTitle = generated
            if direct {
                if let idx = self.sessions.firstIndex(where: { $0.id == sessionID }) {
                    self.sessions[idx].title = title
                    if self.activeSessionId == sessionID {
                        self.activeSessionTitle = title
                    }
                    self.sessionOptions[sessionID]?.generatedTitle = nil
                }
                self.persistCache()
                return
            }
            self.persistCache()
            if !self.isDirectMode, self.healthStatus?.titleUpdates == true {
                await self.syncGeneratedTitle(generated, sessionID: sessionID)
            }
        }
    }

    private func buildDirectSystemPrompt(projectInstructions: String?) -> String {
        var sections = ["你是 TokenBoard 内置的中文对话助手。请直接、清晰、准确地回答用户问题。"]
        var profileParts: [String] = []
        let preferredName = !personalProfile.nickname.isEmpty ? personalProfile.nickname : personalProfile.fullName
        if !preferredName.isEmpty {
            profileParts.append("用户称呼：\(preferredName)")
        }
        if !personalProfile.instructions.isEmpty {
            profileParts.append("偏好指令：\(personalProfile.instructions)")
        }
        if !profileParts.isEmpty {
            sections.append(profileParts.joined(separator: "\n"))
        }
        if let projectInstructions, !projectInstructions.isEmpty {
            sections.append(projectInstructions)
        }
        return sections.joined(separator: "\n\n")
    }

    private static func mapDirectEvent(_ event: DirectParsedEvent, sessionID: String, messageID: String) -> ClaudeSSEEvent {
        switch event {
        case .thinking(let delta):
            return .thinking(delta)
        case .delta(let delta):
            return .delta(delta)
        case .details(let d):
            let mappedSources = d.sources?.map { ClaudeChatSource(url: $0.url, title: $0.title) }
            return .details(ClaudeChatDetails(
                summary: d.summary,
                sources: mappedSources,
                searchQueries: d.searchQueries,
                contextTokens: d.contextTokens
            ))
        case .done:
            return .done(sessionId: sessionID, messageId: messageID)
        }
    }

    private func syncGeneratedTitle(_ generated: ClaudeGeneratedTitle, sessionID: String) async {
        let revision = sessionListRevision
        guard !isDirectMode, !sessionID.hasPrefix("direct-"), sessionOptions[sessionID]?.title == nil,
              sessions.first(where: { $0.id == sessionID })?.title == generated.previousTitle,
              let updated = try? await ClaudeChatClient.persistGeneratedTitle(generated, sessionID: sessionID),
              revision == sessionListRevision,
              sessionOptions[sessionID]?.generatedTitle == generated,
              let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        sessions[index] = updated
        // A session-list fetch started before the title write can still return the provisional title.
        if updated.title != generated.title {
            sessionOptions[sessionID]?.generatedTitle = nil
        }
        if activeSessionId == sessionID { activeSessionTitle = updated.title }
        persistCache()
    }

    private func upsertSession(_ session: ClaudeChatSession) {
        guard !confirmedSessionDeletes.contains(session.id) else { return }
        if let index = sessions.firstIndex(where: { $0.id == session.id }) {
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
    }

    private var cachePayload: ClaudeChatCachePayload {
        ClaudeChatCachePayload(
            sessions: sessions,
            messagesBySession: messagesCache,
            sessionOptions: sessionOptions,
            projects: projects,
            sessionListSyncedAt: lastSyncedAt,
            pendingFirstSessionIds: pendingFirstSessionIds,
            personalProfile: gatewayProfile
        )
    }

    private func persistCache(immediately: Bool = false) {
        guard cacheState == .ready else {
            hasDeferredSave = true
            return
        }
        var payload = cachePayload
        #if DEBUG
        if isDebugProofMode {
            payload.sessions.removeAll { $0.id.hasPrefix("demo-") }
            payload.messagesBySession = messagesCache.filter { !$0.key.hasPrefix("demo-") }
            payload.sessionOptions = sessionOptions.filter { !$0.key.hasPrefix("demo-") }
        }
        #endif
        ClaudeChatLocalCache.save(payload, immediately: immediately)
    }
}

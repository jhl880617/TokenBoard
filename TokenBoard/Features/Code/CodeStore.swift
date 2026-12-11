import Foundation
import Observation
import SwiftUI

@Observable
@MainActor
final class CodeStore {
    var hostStatus: CodeHostStatus?
    var activeRouteLabel: String = "未连接"
    var isRefreshing = false
    var statusError: String?

    var sessions: [CodeSessionSummary] = []
    var projects: [CodeProject] = []
    var scheduledTasks: [CodeScheduledTask] = []
    var archivedSessions: [CodeSessionSummary] = []
    var activeSession: CodeSessionSummary?
    var timeline: [CodeTimelineItem] = []
    var pendingApprovals: [CodeApprovalRequest] = []
    var queuedRuns: [CodeQueuedRun] = []
    var availableCommands: [CodeSlashCommand] = []
    var availableModels: [CodeModelOption] = []
    var availableRuntimeModes: [String] = []
    var availableInteractionModes: [String] = []
    var gitSummary: CodeGitSummary?

    var latestSeq: Int = 0
    var isSessionLoading = false
    var isSubmittingApproval = false
    var isDiffLoading = false
    var currentDiff: CodeDiffResponse?
    var diffError: String?
    var sessionError: String?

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
    @ObservationIgnored private var resourcesTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var streamingAssistantID: String?
    @ObservationIgnored private var isForeground = true
    @ObservationIgnored private var sessionLoadGeneration: Int = 0

    @ObservationIgnored private var preparedSessionID: String?
    @ObservationIgnored private var cachedTimelines: [String: [CodeTimelineItem]] = [:]
    @ObservationIgnored private var workspaceLoadGeneration = 0
    @ObservationIgnored private var defaultWorkspaces: (fetchTime: Date, value: CodeWorkspacesResponse)?
    @ObservationIgnored private var attachmentCache: [String: Data] = [:]

    init() {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if args.contains("--claude-code-empty-demo") {
            isDebugEmptyDemo = true
        } else if args.contains("--claude-code-demo") || args.contains("--claude-code-session-demo") || args.contains("--claude-code-diff-demo") {
            isDebugDemoMode = true
            hostStatus = CodeDemoFixtures.demoHostStatus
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
                availableModels = Self.debugModels
                currentDiff = CodeDemoFixtures.demoDiff
                gitSummary = CodeGitSummary(isGitRepo: true, branch: "main", added: 51, removed: 12, changedFiles: 3)
                presentDiffSheetForDebug = args.contains("--claude-code-diff-demo")
            }
        }
        #endif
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
        configurationVersion += 1
        refreshGeneration += 1
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
        defaultWorkspaces = nil
        workspaceLoadGeneration += 1
        isWorkspacesLoading = false
        cachedTimelines.removeAll()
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

    func handleScenePhaseChange(_ phase: ScenePhase) {
        switch phase {
        case .active:
            isForeground = true
            if let sid = activeSession?.id {
                if streamTask == nil && !isSessionLoading {
                    Task { await openSession(sid) }
                }
            } else {
                Task { await refreshAllIfAuto() }
            }
        case .inactive, .background:
            isForeground = false
            stopEventStream()
        @unknown default:
            break
        }
    }

    func refreshAllIfAuto() async {
        let autoCheck = UserDefaults.standard.object(forKey: ClaudeFeaturePreference.codeAutoHealthKey) as? Bool ?? true
        guard autoCheck else { return }
        await refreshAll(silent: true)
    }

    private var refreshGeneration = 0

    func refreshAll(silent: Bool = false) async {
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        guard isConfigured else {
            hostStatus = nil
            statusError = "尚未连接 T3"
            return
        }
        if !silent { isRefreshing = true }
        if let refreshTask {
            await refreshTask.value
            return
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { await fetchIndex(generation: generation, force: !silent) }
        refreshTask = task
        await task.value
        if refreshGeneration == generation {
            refreshTask = nil
            isRefreshing = false
        }
    }

    private func fetchIndex(generation: Int, force: Bool) async {
        async let statusFailure = updateHostStatus(generation: generation)
        var listFailure: String?
        do {
            let list = try await T3CodeBackend.shared.listSessions(engine: "all", force: force)
            guard !Task.isCancelled, refreshGeneration == generation else { return }
            let unavailable = Set(list.unavailableEngines ?? [])
            let receivedIDs = Set(list.sessions.map(\.id))
            let retained = sessions.filter { unavailable.contains($0.engine) && !receivedIDs.contains($0.id) }
            sessions = (list.sessions + retained).sorted { $0.updatedAt > $1.updatedAt }
            if let projects = list.projects { self.projects = projects }
        } catch is CancellationError {
            return
        } catch {
            listFailure = error.localizedDescription
        }
        let hostFailure = await statusFailure
        guard !Task.isCancelled, refreshGeneration == generation else { return }
        statusError = listFailure ?? hostFailure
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

    private var modelsEngine: String?

    func loadModels(force: Bool = false, engine explicitEngine: String? = nil) async {
        let engine = explicitEngine ?? activeSession?.engine ?? "all"
        #if DEBUG
        if isDebugDemoMode {
            availableModels = Self.debugModels
            return
        }
        #endif
        if !force && modelsEngine == engine && !availableModels.isEmpty { return }
        guard isConfigured else { return }
        if modelsEngine == engine && isModelsLoading { return }
        modelsEngine = engine
        availableModels = []
        isModelsLoading = true
        defer { if modelsEngine == engine { isModelsLoading = false } }
        if let models = try? await T3CodeBackend.shared.listModels(force: force, engine: engine), modelsEngine == engine {
            availableModels = models
        }
    }

    func cachedPreview(for id: String) -> [CodeTimelineItem] {
        if let items = cachedTimelines[id] { return Array(items.suffix(12)) }
        #if DEBUG
        if isDebugDemoMode, !id.hasPrefix("demo-new-") { return Array(CodeDemoFixtures.demoTimeline.suffix(12)) }
        #endif
        return []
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
    }

    func organizeSession(id: String, action: String, snoozedUntil: Date? = nil) async throws {
        let formatter = ISO8601DateFormatter()
        try await T3CodeBackend.shared.organizeThread(
            id: id,
            action: action,
            snoozedUntil: snoozedUntil.map { formatter.string(from: $0) }
        )
        await refreshAll()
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
            cachedTimelines[id] = nil
        } else if let i = sessions.firstIndex(where: { $0.id == id }) {
            sessions[i].archived = action == "archive"
        }
    }

    func openSession(_ id: String) async {
        #if DEBUG
        if isDebugDemoMode, let demo = sessions.first(where: { $0.id == id }) {
            activeSession = demo
            timeline = id.hasPrefix("demo-new-") ? [] : CodeDemoFixtures.demoTimeline
            pendingApprovals = id == "demo-pi-code-1" ? [CodeDemoFixtures.demoApproval] : []
            availableCommands = CodeDemoFixtures.demoCommands
            availableModels = Self.debugModels
            gitSummary = CodeGitSummary(isGitRepo: true, branch: demo.gitBranch, added: demo.gitAdded, removed: demo.gitRemoved, changedFiles: 3)
            sessionError = nil
            return
        }
        #endif

        sessionLoadGeneration += 1
        let gen = sessionLoadGeneration
        stopEventStream()
        resourcesTask?.cancel()
        resourcesTask = nil
        sessionError = nil
        if preparedSessionID == id, activeSession?.id == id {
            preparedSessionID = nil
            startEventStream(for: id)
            loadSessionResources(for: id, generation: gen)
            return
        }
        preparedSessionID = nil
        if activeSession?.id != id {
            timeline = cachedTimelines[id] ?? []
            pendingApprovals = []
            queuedRuns = []
            currentDiff = nil
            availableCommands = []
            availableRuntimeModes = []
            availableInteractionModes = []
            if modelsEngine != sessions.first(where: { $0.id == id })?.engine {
                modelsEngine = nil
                availableModels = []
                isModelsLoading = false
            }
            streamingAssistantID = nil
            activeSession = sessions.first(where: { $0.id == id })
        }
        isSessionLoading = true
        do {
            let (detail, route) = try await T3CodeBackend.shared.getSessionDetail(id: id, withResources: false)
            guard !Task.isCancelled, sessionLoadGeneration == gen else { return }
            activeRouteLabel = route
            applyDetail(detail)
            activeSession?.unread = false
            Task { try? await T3CodeBackend.shared.visitThread(id: id) }
            isSessionLoading = false
            startEventStream(for: id)
            loadSessionResources(for: id, generation: gen)
        } catch {
            guard sessionLoadGeneration == gen else { return }
            isSessionLoading = false
            if !Task.isCancelled { sessionError = error.localizedDescription }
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
            if !res.models.isEmpty {
                self.modelsEngine = self.activeSession?.engine
                self.availableModels = res.models
            }
            self.availableRuntimeModes = res.runtimeModes
            self.availableInteractionModes = res.interactionModes
        }
    }

    func leaveSession() {
        if let id = activeSession?.id, !timeline.isEmpty {
            if cachedTimelines.count >= 4, cachedTimelines[id] == nil, let oldest = cachedTimelines.keys.first {
                cachedTimelines[oldest] = nil
            }
            cachedTimelines[id] = Array(timeline.suffix(80))
        }
        sessionLoadGeneration += 1
        isSessionLoading = false
        stopEventStream()
        resourcesTask?.cancel()
        resourcesTask = nil
        activeSession = nil
        latestSeq = 0
        timeline = []
        pendingApprovals = []
        queuedRuns = []
        currentDiff = nil
        sessionError = nil
        streamingAssistantID = nil
    }

    func createSession(
        cwd: String,
        engine: String = "pi",
        model: String? = nil,
        thinkingLevel: String? = nil,
        title: String? = nil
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
                running: false,
                awaitingApproval: false,
                activeClients: 1,
                clientKinds: ["ios"],
                gitBranch: "main",
                gitAdded: 0,
                gitRemoved: 0,
                sessionPath: nil,
                preview: ""
            )
            sessions.insert(created, at: 0)
            activeSession = created
            timeline = []
            pendingApprovals = []
            availableCommands = CodeDemoFixtures.demoCommands
            availableModels = Self.debugModels
            return id
        }
        #endif

        do {
            let detail = try await T3CodeBackend.shared.createSession(
                cwd: cwd,
                engine: engine,
                model: model,
                thinkingLevel: thinkingLevel,
                title: title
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
        attachments: [CodeAttachmentUpload] = []
    ) async -> Bool {
        guard let session = activeSession else { return false }
        return await sendMessage(
            rawText,
            sessionID: session.id,
            mode: mode ?? (session.running ? "steer" : "prompt"),
            attachments: attachments
        )
    }

    @discardableResult
    private func sendMessage(
        _ rawText: String,
        sessionID sid: String,
        mode: String,
        attachments: [CodeAttachmentUpload] = [],
        errorPrefix: String = ""
    ) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return false }
        if activeSession?.id == sid { sessionError = nil }

        #if DEBUG
        if isDebugDemoMode {
            guard activeSession?.id == sid else { return false }
            let mapped = attachments.map { CodeTimelineAttachment(kind: $0.kind, name: $0.name, mimeType: $0.mimeType) }
            timeline.append(
                CodeTimelineItem(
                    id: "local-demo-\(UUID().uuidString)",
                    role: "user",
                    text: text,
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

        do {
            try await T3CodeBackend.shared.sendMessage(
                sessionId: sid,
                text: text,
                mode: mode,
                attachments: attachments
            )
            if activeSession?.id == sid {
                activeSession?.running = true
            }
            return true
        } catch {
            if activeSession?.id == sid { sessionError = errorPrefix + error.localizedDescription }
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

    func resolveApproval(
        _ req: CodeApprovalRequest,
        confirmed: Bool? = nil,
        value: String? = nil,
        cancelled: Bool = false,
        followUp: String? = nil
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
                    requestId: req.id,
                    confirmed: confirmed,
                    value: value,
                    cancelled: cancelled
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
        if let followUp {
            await sendMessage(
                followUp,
                sessionID: req.sessionId,
                mode: "steer",
                errorPrefix: "审批已处理，说明发送失败。"
            )
        }
    }

    func updateConfig(model: String? = nil, thinkingLevel: String? = nil, title: String? = nil) async {
        guard let sid = activeSession?.id else { return }
        #if DEBUG
        if isDebugDemoMode {
            if let model { activeSession?.model = model }
            if let thinkingLevel { activeSession?.thinkingLevel = thinkingLevel }
            if let title { activeSession?.title = title }
            return
        }
        #endif
        do {
            try await T3CodeBackend.shared.updateConfig(
                sessionId: sid,
                model: model,
                thinkingLevel: thinkingLevel,
                title: title
            )
            guard activeSession?.id == sid else { return }
            if let model { activeSession?.model = model }
            if let thinkingLevel { activeSession?.thinkingLevel = thinkingLevel }
            if let title { activeSession?.title = title }
            if let i = sessions.firstIndex(where: { $0.id == sid }) {
                if let model { sessions[i].model = model }
                if let thinkingLevel { sessions[i].thinkingLevel = thinkingLevel }
                if let title { sessions[i].title = title }
            }
        } catch {
            if activeSession?.id == sid { sessionError = error.localizedDescription }
        }
    }

    // MARK: - 分叉与合并

    /// 分叉出来的会话记得住原会话，才能提供「合并回原会话」。
    private static let forkParentsKey = "code.forkParents"

    var forkParentId: String? {
        guard let id = activeSession?.id else { return nil }
        return UserDefaults.standard.dictionary(forKey: Self.forkParentsKey)?[id] as? String
    }

    @discardableResult
    func forkCurrentSession() async -> Bool {
        guard let id = activeSession?.id else { return false }
        do {
            guard let newId = try await T3CodeBackend.shared.forkThread(sessionId: id) else {
                sessionError = "服务端没有返回新会话。"
                return false
            }
            var map = UserDefaults.standard.dictionary(forKey: Self.forkParentsKey) ?? [:]
            map[newId] = id
            UserDefaults.standard.set(map, forKey: Self.forkParentsKey)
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
            var map = UserDefaults.standard.dictionary(forKey: Self.forkParentsKey) ?? [:]
            map.removeValue(forKey: id)
            UserDefaults.standard.set(map, forKey: Self.forkParentsKey)
            return true
        } catch {
            sessionError = error.localizedDescription
            return false
        }
    }

    func loadArchivedSessions() async {
        do {
            archivedSessions = try await T3CodeBackend.shared.archivedSessions()
        } catch {
            sessionError = error.localizedDescription
        }
    }

    // MARK: - 定时任务

    func loadScheduledTasks() async {
        do {
            scheduledTasks = try await T3CodeBackend.shared.scheduledTasks()
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func setScheduledTask(_ task: CodeScheduledTask, enabled: Bool) async {
        do {
            try await T3CodeBackend.shared.setScheduledTask(id: task.id, enabled: enabled)
            await loadScheduledTasks()
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func deleteScheduledTask(_ task: CodeScheduledTask) async {
        do {
            try await T3CodeBackend.shared.deleteScheduledTask(id: task.id)
            scheduledTasks.removeAll { $0.id == task.id }
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func runScheduledTaskNow(_ task: CodeScheduledTask) async {
        do {
            try await T3CodeBackend.shared.runScheduledTaskNow(id: task.id)
            await loadScheduledTasks()
        } catch {
            sessionError = error.localizedDescription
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

    /// 附件字节（图片预览用），同一个附件只下一回。
    func attachmentData(id: String) async -> Data? {
        if let cached = attachmentCache[id] { return cached }
        guard let data = try? await T3CodeBackend.shared.attachmentData(attachmentId: id) else { return nil }
        attachmentCache[id] = data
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
        guard let sid = activeSession?.id else { return }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        do {
            try await T3CodeBackend.shared.editQueuedRun(sessionId: sid, runId: run.id, text: clean)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func cancelQueuedRun(_ run: CodeQueuedRun) async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.cancelQueuedRun(sessionId: sid, runId: run.id)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func promoteQueuedRun(_ run: CodeQueuedRun) async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.promoteQueuedRun(sessionId: sid, runId: run.id)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    /// 上移 / 下移一条排队消息：按当前列表顺序算「放到谁前面」。
    func moveQueuedRun(_ run: CodeQueuedRun, up: Bool) async {
        guard let sid = activeSession?.id,
              let index = queuedRuns.firstIndex(of: run) else { return }
        let before: String?
        if up {
            guard index > 0 else { return }
            before = queuedRuns[index - 1].id
        } else {
            guard index + 1 < queuedRuns.count else { return }
            before = index + 2 < queuedRuns.count ? queuedRuns[index + 2].id : nil
        }
        do {
            try await T3CodeBackend.shared.reorderQueuedRun(sessionId: sid, runId: run.id, beforeRunId: before)
        } catch {
            sessionError = error.localizedDescription
        }
    }

    func resumeQueue() async {
        guard let sid = activeSession?.id else { return }
        do {
            try await T3CodeBackend.shared.resumeQueue(sessionId: sid)
        } catch {
            sessionError = error.localizedDescription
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

    /// 回答智能体的提问；answers 是「问题 id → 选中的值」。
    func answerQuestions(_ request: CodeApprovalRequest, answers: [String: [String]]) async {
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
                answers: answers
            )
        } catch {
            sessionError = error.localizedDescription
            return
        }
        pendingApprovals.removeAll { $0.id == request.id }
        activeSession?.awaitingApproval = !pendingApprovals.isEmpty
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
        } catch {
            if activeSession?.id == sid { diffError = error.localizedDescription }
        }
    }

    // MARK: - Private SSE Stream Handling

    private func applyDetail(_ detail: CodeSessionDetailResponse) {
        activeSession = detail.session
        timeline = detail.timeline
        pendingApprovals = detail.pendingApprovals
        if !detail.commands.isEmpty { availableCommands = detail.commands }
        if !detail.models.isEmpty {
            modelsEngine = detail.session.engine
            availableModels = detail.models
        }
        gitSummary = detail.git
        latestSeq = detail.latestSeq
    }

    private func stopEventStream() {
        streamTask?.cancel()
        streamTask = nil
    }

    private func startEventStream(for sessionId: String) {
        stopEventStream()
        guard activeSession?.readOnly != true else { return }
        #if DEBUG
        if isDebugDemoMode { return }
        #endif
        streamTask = Task { [weak self] in
            var backoffSeconds: Double = 1.0
            while !Task.isCancelled {
                guard let self, self.isForeground, self.activeSession?.id == sessionId else { break }
                let stream = T3CodeBackend.shared.streamEvents(sessionId: sessionId, afterSeq: self.latestSeq)
                do {
                    for try await evt in stream {
                        backoffSeconds = 1.0
                        guard !Task.isCancelled, self.activeSession?.id == sessionId else { break }
                        self.handleSSEEvent(evt)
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

    private func handleSSEEvent(_ evt: CodeSSEEvent) {
        if let seq = evt.seq {
            latestSeq = max(latestSeq, seq)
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
            if let running = payload["running"]?.boolValue {
                activeSession?.running = running
            }
            if let awaiting = payload["awaitingApproval"]?.boolValue {
                activeSession?.awaitingApproval = awaiting
            }
            if let ctx = payload["contextTokens"]?.intValue {
                activeSession?.contextTokens = ctx
            }
            if let win = payload["contextWindow"]?.intValue {
                activeSession?.contextWindow = win
            }
            if let turnDur = payload["turnDurationMs"]?.intValue {
                if let idx = timeline.lastIndex(where: { $0.role == "assistant" }), timeline[idx].durationMs == nil {
                    timeline[idx].durationMs = Double(turnDur)
                }
            }
        case "user_message":
            let id = payload["id"]?.stringValue ?? "sse-u-\(evt.seq ?? Int.random(in: 1...9999))"
            let text = payload["text"]?.stringValue ?? ""
            let attached = payload["attachments"]?.decode(as: [CodeTimelineAttachment].self)
            guard (!text.isEmpty || !(attached?.isEmpty ?? true)), !timeline.contains(where: { $0.id == id }) else { return }
            timeline.append(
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
                timeline.append(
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
            ensureAssistantItem(id: mid, timestamp: evt.timestamp)
            if let idx = timeline.lastIndex(where: { $0.id == mid }) {
                timeline[idx].thinking += delta
            }
        case "text_delta":
            let mid = payload["messageId"]?.stringValue ?? streamingAssistantID ?? "live-asst"
            let delta = payload["delta"]?.stringValue ?? ""
            guard !delta.isEmpty else { return }
            ensureAssistantItem(id: mid, timestamp: evt.timestamp)
            if let idx = timeline.lastIndex(where: { $0.id == mid }) {
                timeline[idx].text += delta
            }
        case "assistant_done":
            let mid = payload["messageId"]?.stringValue ?? streamingAssistantID ?? "live-asst"
            ensureAssistantItem(id: mid, timestamp: evt.timestamp)
            if let idx = timeline.lastIndex(where: { $0.id == mid }) {
                if let finalTxt = payload["text"]?.stringValue, !finalTxt.isEmpty {
                    timeline[idx].text = finalTxt
                    activeSession?.preview = String(finalTxt.prefix(100))
                }
                if let finalThink = payload["thinking"]?.stringValue, !finalThink.isEmpty {
                    timeline[idx].thinking = finalThink
                }
                if case .int(let dur) = payload["durationMs"] {
                    timeline[idx].durationMs = Double(dur)
                } else if case .double(let dur) = payload["durationMs"] {
                    timeline[idx].durationMs = dur
                }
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
            if let idx = timeline.lastIndex(where: { $0.id == itemId }) {
                timeline[idx].toolCall = tc
            } else {
                timeline.append(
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
            guard let item = payload["item"]?.decode(as: CodeTimelineItem.self) else { return }
            let duplicate = item.role == "user" && item.runId != nil
                ? timeline.lastIndex { $0.role == "user" && $0.runId == item.runId && $0.text == item.text }
                : nil
            if let idx = duplicate ?? timeline.lastIndex(where: { $0.id == item.id }) {
                timeline[idx] = item
            } else {
                timeline.append(item)
            }
            if item.role == "assistant", !item.text.isEmpty {
                activeSession?.preview = String(item.text.prefix(100))
            }
        case "approval_request":
            guard let req = payload["request"]?.decode(as: CodeApprovalRequest.self) else { return }
            if !pendingApprovals.contains(where: { $0.id == req.id }) {
                pendingApprovals.append(req)
            }
            activeSession?.awaitingApproval = true
        case "queue_changed":
            if let queue = payload["queue"]?.decode(as: [CodeQueuedRun].self) {
                queuedRuns = queue
            }
        case "approval_resolved":
            if let rid = payload["requestId"]?.stringValue {
                pendingApprovals.removeAll { $0.id == rid }
            }
            activeSession?.awaitingApproval = !pendingApprovals.isEmpty
        case "config_changed":
            if let title = payload["title"]?.stringValue { activeSession?.title = title }
            if let model = payload["model"]?.stringValue { activeSession?.model = model }
            if let thinking = payload["thinkingLevel"]?.stringValue { activeSession?.thinkingLevel = thinking }
        case "timeline_sync":
            if let sess = payload["session"]?.decode(as: CodeSessionSummary.self) {
                activeSession = sess
            }
            if let items = payload["timeline"]?.decode(as: [CodeTimelineItem].self) {
                timeline = items
            }
            if let approvals = payload["approvals"]?.decode(as: [CodeApprovalRequest].self) {
                pendingApprovals = approvals
                activeSession?.awaitingApproval = !approvals.isEmpty
            }
        case "notice":
            if let msg = payload["message"]?.stringValue, !msg.isEmpty {
                let itemID = "notice-\(evt.seq ?? Int.random(in: 1...9999))"
                guard !timeline.contains(where: { $0.id == itemID }) else { return }
                timeline.append(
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

    private func ensureAssistantItem(id: String, timestamp: String?) {
        guard !timeline.contains(where: { $0.id == id }) else { return }
        timeline.append(
            CodeTimelineItem(
                id: id,
                role: "assistant",
                text: "",
                thinking: "",
                model: activeSession?.model,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: activeSession?.engine ?? "pi",
                timestamp: timestamp ?? "",
                toolCall: nil
            )
        )
    }
}

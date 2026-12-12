import Foundation

enum T3CodeError: LocalizedError, Sendable {
    case notConfigured
    case missingToken
    case httpStatus(Int, String)
    case invalidResponse
    case disconnected
    case timeout

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未连接 T3，请前往「设置 → 连接」完成配对。"
        case .missingToken:
            return "缺少 T3 访问令牌，请重新配对。"
        case .httpStatus(let code, let detail):
            if code == 401 || code == 403 { return "T3 鉴权失败（\(code)），请重新配对。" }
            return detail.isEmpty ? "T3 请求失败（HTTP \(code)）" : detail
        case .invalidResponse:
            return "T3 返回格式异常"
        case .disconnected:
            return "T3 连接已断开，正在重连。"
        case .timeout:
            return "T3 响应超时，请稍后重试。"
        }
    }
}

/// 一条线路的实时状态：是否正在使用、上次为什么连不上。
struct T3RouteState: Sendable, Equatable, Identifiable {
    let route: T3Route
    var isActive: Bool
    var failure: String?

    var id: String { route.url }
}

/// 连接相位：界面只认这个，不再靠缓存快照猜「已连接」。
enum CodeLinkPhase: Sendable, Equatable {
    case offline
    case connecting
    case connected
    case reconnecting(attempt: Int)
    case failed(String)

    var isConnected: Bool { self == .connected }

    var isBusy: Bool {
        switch self {
        case .connecting, .reconnecting: return true
        default: return false
        }
    }
}

struct T3ConnectionSnapshot: Sendable, Equatable {
    var isConnected = false
    var activeURL: String?
    var lastError: String?
    var routes: [T3RouteState] = []
}

/// 一条搜索命中：哪个会话、谁说的、命中片段。
struct T3ThreadSearchMatch: Sendable, Identifiable, Equatable {
    let threadId: String
    let projectId: String?
    let source: String
    let snippet: String
    let messageCreatedAt: String?

    var id: String { "\(threadId)|\(source)|\(messageCreatedAt ?? "")" }
}

/// 直接连 T3：把 CodeStore 需要的读写能力全部落到 T3 的 WebSocket 协议上。
actor T3CodeBackend {
    static let shared = T3CodeBackend()

    private struct StatusSnapshot: Equatable {
        var running = false
        var awaiting = false
        var title = ""
        var model: String?
        var thinking: String?
        var usedTokens: Int?
        var contextWindow: Int?
    }

    private struct ThreadStream {
        var task: Task<Void, Never>?
        var subscription = UUID()
        var projection: CodeJSONValue?
        var items: [String: CodeJSONValue] = [:]
        var order: [String] = []
        var messages: [String: CodeJSONValue] = [:]
        var runs: [String: CodeJSONValue] = [:]
        var runtimeRequests: [String: CodeJSONValue] = [:]
        var approvals: [String: T3Mapping.ApprovalContext] = [:]
        var consumers: [UUID: AsyncThrowingStream<CodeSSEEvent, Error>.Continuation] = [:]
        var serverSequence = 0
        var emitSequence = 0
        var hasSnapshot = false
        var historyCursor: String? = nil
        var hasMoreHistory = false
        var status = StatusSnapshot()
        var queueSignature = ""
    }

    private let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 12
        return URLSession(configuration: configuration)
    }()

    private var client: T3Client?
    private var activeBaseURL: URL?
    private var shellTask: Task<Void, Never>?
    private var configTask: Task<Void, Never>?
    private var connecting: Task<Void, Error>?
    private var rows: [String: CodeJSONValue] = [:]
    private var archivedRows: [String: CodeJSONValue] = [:]
    private var projectsById: [String: CodeJSONValue] = [:]
    private var hasShellSnapshot = false
    private var config: CodeJSONValue?
    private var threadStreams: [String: ThreadStream] = [:]
    private var approvalContexts: [String: T3Mapping.ApprovalContext] = [:]
    private var shellConsumers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var routeFailures: [String: String] = [:]
    private var lastConnectError: String?
    private var linkPhase: CodeLinkPhase = .offline
    private var linkConsumers: [UUID: AsyncStream<CodeLinkPhase>.Continuation] = [:]
    private var reconnectTask: Task<Void, Never>?

    private var routeLabel: String {
        guard let activeBaseURL else { return "未连接" }
        return ConnectionSettings.routeLabel(for: activeBaseURL.absoluteString)
    }

    /// 实时订阅主机/会话列表变更事件（供 Code 列表页自动刷新运行状态、审批与新会话）。
    nonisolated func observeShellUpdates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeShellObserver(token: token) }
        }
        Task { await self.addShellObserver(token: token, continuation: continuation) }
        return stream
    }

    private func addShellObserver(token: UUID, continuation: AsyncStream<Void>.Continuation) {
        shellConsumers[token] = continuation
    }

    private func removeShellObserver(token: UUID) {
        shellConsumers.removeValue(forKey: token)
    }

    private func notifyShellObservers() {
        for continuation in shellConsumers.values {
            continuation.yield(())
        }
    }

    /// 前台唤醒时轻探 WebSocket 活性；若已半开假死则主动断开以便立刻重连。
    func verifyConnectionOnForeground() async {
        guard let current = client else { return }
        let alive = await current.probeConnection(timeoutSeconds: 2.5)
        if !alive {
            await teardown()
            notifyShellObservers()
            startReconnectLoop()
        }
    }

    /// 直接读取当前内存中的最新宿主状态、会话与项目快照（无需额外网络往返）。
    func currentCachedShellSnapshot() -> (
        status: CodeHostStatus,
        route: String,
        list: CodeSessionsListResponse
    )? {
        guard client != nil, hasShellSnapshot else { return nil }
        let threads = Array(rows.values) + Array(archivedRows.values)
        let status = T3Mapping.hostStatus(
            config: config,
            label: T3Settings.label.isEmpty ? nil : T3Settings.label,
            threads: threads,
            ok: true
        )
        let sessions = T3Mapping.sessions(shell: shellValue(), config: config)
            .sorted { lhs, rhs in
                let left = lhs.pinnedAt != nil
                let right = rhs.pinnedAt != nil
                if left != right { return left }
                return lhs.updatedAt > rhs.updatedAt
            }
        let projects = T3Mapping.projects(shell: shellValue(), sessions: sessions)
        return (
            status,
            routeLabel,
            CodeSessionsListResponse(sessions: sessions, unavailableEngines: nil, projects: projects)
        )
    }

    // MARK: - 连接相位

    nonisolated func observeLinkPhase() -> AsyncStream<CodeLinkPhase> {
        let (stream, continuation) = AsyncStream<CodeLinkPhase>.makeStream()
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeLinkObserver(token: token) }
        }
        Task { await self.addLinkObserver(token: token, continuation: continuation) }
        return stream
    }

    func currentLinkPhase() -> CodeLinkPhase { linkPhase }

    private func addLinkObserver(token: UUID, continuation: AsyncStream<CodeLinkPhase>.Continuation) {
        linkConsumers[token] = continuation
        continuation.yield(linkPhase)
    }

    private func removeLinkObserver(token: UUID) {
        linkConsumers.removeValue(forKey: token)
    }

    private func setPhase(_ next: CodeLinkPhase) {
        guard linkPhase != next else { return }
        linkPhase = next
        for continuation in linkConsumers.values { continuation.yield(next) }
    }

    /// socket 断了：立刻把状态推到「重连中」，并自己按线路顺序重连，不再等用户点重试。
    private func handleUnexpectedDrop() {
        guard client != nil else { return }
        client = nil
        activeBaseURL = nil
        hasShellSnapshot = false
        rows.removeAll()
        archivedRows.removeAll()
        projectsById.removeAll()
        notifyShellObservers()
        startReconnectLoop()
    }

    private func startReconnectLoop() {
        guard reconnectTask == nil else { return }
        reconnectTask = Task { [weak self] in
            await self?.runReconnectLoop()
        }
    }

    private func runReconnectLoop() async {
        let delays: [Double] = [2, 3, 5, 8, 13, 21, 30]
        var attempt = 0
        while !Task.isCancelled {
            attempt += 1
            setPhase(.reconnecting(attempt: attempt))
            do {
                try await ensureConnected()
                lastConnectError = nil
                setPhase(.connected)
                notifyShellObservers()
                reconnectTask = nil
                return
            } catch {
                lastConnectError = mapped(error).localizedDescription
            }
            let delay = delays[min(attempt - 1, delays.count - 1)]
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        reconnectTask = nil
    }

    private func cancelReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = nil
    }

    // MARK: - 连接

    func resetRoutePreference() async {
        await teardown()
    }

    private func ensureConnected() async throws {
        if client != nil { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connectNow() }
        connecting = task
        defer { connecting = nil }
        try await task.value
    }

    private func connectNow() async throws {
        let candidates = T3Settings.candidateURLs
        guard !candidates.isEmpty else { throw T3CodeError.notConfigured }
        let token: String
        do { token = try T3Settings.token() } catch { throw T3CodeError.missingToken }

        setPhase(.connecting)
        var lastError: Error = T3CodeError.notConfigured
        // 先并发探一遍所有线路的 .well-known，谁先答就先连谁：不必等死线路超时。
        for candidate in await rankedCandidates(candidates) {
            guard let url = URL(string: candidate) else { continue }
            let newClient = T3Client(
                credentials: T3Credentials(baseURL: url, accessToken: token),
                session: session
            )
            do {
                try await newClient.connect()
                await newClient.onUnexpectedDrop { [weak self] in
                    Task { await self?.handleUnexpectedDrop() }
                }
                client = newClient
                activeBaseURL = url
                startShellSubscription()
                startConfigSubscription()
                persistRoutes()
                routeFailures[candidate] = nil
                lastConnectError = nil
                T3Settings.lastGoodURL = candidate
                cancelReconnectLoop()
                // 握手成功就算连上：绿点不必等 shell/config 快照回来（那还要多一轮往返）。
                setPhase(.connected)
                try await waitForShell()
                try? await waitForConfig()
                return
            } catch {
                let failure = mapped(error)
                lastError = failure
                routeFailures[candidate] = failure.localizedDescription
                client = nil
                activeBaseURL = nil
                hasShellSnapshot = false
                await newClient.disconnect()
            }
        }
        lastConnectError = lastError.localizedDescription
        setPhase(.failed(mapped(lastError).localizedDescription))
        throw lastError
    }

    // MARK: - 线路状态

    func connectionSnapshot() -> T3ConnectionSnapshot {
        T3ConnectionSnapshot(
            isConnected: linkPhase.isConnected,
            activeURL: activeBaseURL?.absoluteString,
            lastError: lastConnectError,
            routes: T3Settings.routes.map { route in
                T3RouteState(
                    route: route,
                    isActive: linkPhase.isConnected && T3Settings.sameRoute(route.url, activeBaseURL?.absoluteString),
                    failure: routeFailures[route.url]
                )
            }
        )
    }

    /// 断开后按顺序重试全部线路，返回每条线路的结果。
    func reconnect() async -> T3ConnectionSnapshot {
        await teardown()
        routeFailures.removeAll()
        lastConnectError = nil
        do {
            try await ensureConnected()
        } catch {
            lastConnectError = error.localizedDescription
        }
        return connectionSnapshot()
    }

    /// 上次连通的线路排最前，其余并发探活，最快的那个先返回；没探到就按原顺序回退。
    private func rankedCandidates(_ candidates: [String]) async -> [String] {
        var ordered = candidates
        if let last = T3Settings.lastGoodURL,
           let index = ordered.firstIndex(where: { T3Settings.sameRoute($0, last) }) {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 4
        let probeSession = URLSession(configuration: configuration)
        defer { probeSession.finishTasksAndInvalidate() }

        var first: String?
        await withTaskGroup(of: (String, Bool).self) { group in
            for candidate in ordered {
                group.addTask {
                    guard let url = URL(string: candidate) else { return (candidate, false) }
                    let reachable = (try? await T3Client.fetchDescriptor(baseURL: url, session: probeSession)) != nil
                    return (candidate, reachable)
                }
            }
            for await (candidate, reachable) in group where reachable {
                first = candidate
                group.cancelAll()
                break
            }
        }
        guard let first else { return ordered }
        return [first] + ordered.filter { $0 != first }
    }

    private func waitForShell(timeout: Double = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !hasShellSnapshot {
            if client == nil { throw T3CodeError.disconnected }
            if Date() > deadline { throw T3CodeError.timeout }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func waitForConfig(timeout: Double = 8) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while config == nil {
            if client == nil { throw T3CodeError.disconnected }
            if Date() > deadline { throw T3CodeError.timeout }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func persistRoutes() {
        var routes = config?.t3Array("directEndpoints").compactMap { $0.t3String("httpBaseUrl") } ?? []
        // 局域网优先用主机名：T3 给的 IP 会随路由器变化。
        if let hostname = config?.t3String("hostname"), !hostname.isEmpty,
           let port = routes.compactMap({ URL(string: $0)?.port }).first {
            var components = URLComponents()
            components.scheme = "http"
            components.host = hostname
            components.port = port
            if let url = components.url?.absoluteString { routes.insert(url, at: 0) }
        }
        guard !routes.isEmpty else { return }
        T3Settings.saveRoutes(routes)
    }

    private func teardown() async {
        cancelReconnectLoop()
        let current = client
        client = nil
        activeBaseURL = nil
        shellTask?.cancel()
        configTask?.cancel()
        shellTask = nil
        configTask = nil
        rows.removeAll()
        archivedRows.removeAll()
        projectsById.removeAll()
        hasShellSnapshot = false
        config = nil
        for (_, state) in threadStreams {
            state.task?.cancel()
            for consumer in state.consumers.values { consumer.finish(throwing: T3CodeError.disconnected) }
        }
        threadStreams.removeAll()
        approvalContexts.removeAll()
        await current?.disconnect()
    }

    private func mapped(_ error: Error) -> Error {
        guard let error = error as? T3ClientError else { return error }
        switch error {
        case .httpStatus(let code, let detail): return T3CodeError.httpStatus(code, detail)
        case .notConnected, .connectionClosed: return T3CodeError.disconnected
        default: return error
        }
    }

    private func call(_ method: String, payload: CodeJSONValue = .object([:])) async throws -> CodeJSONValue {
        guard let client else { throw T3CodeError.disconnected }
        do { return try await client.call(method, payload: payload) }
        catch { throw mapped(error) }
    }

    private func json(_ value: some Encodable) -> CodeJSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(CodeJSONValue.self, from: data) else { return .null }
        return decoded
    }

    // MARK: - Shell / Config 订阅

    private func startShellSubscription() {
        shellTask?.cancel()
        shellTask = Task { [weak self] in
            guard let self, let client = await self.client else { return }
            let stream = await client.subscribe("orchestration.subscribeShell")
            do {
                for try await value in stream { await self.handleShellValue(value) }
                await self.teardown()
            } catch {
                await self.teardown()
            }
        }
    }

    private func startConfigSubscription() {
        configTask?.cancel()
        configTask = Task { [weak self] in
            guard let self, let client = await self.client else { return }
            let stream = await client.subscribe("subscribeServerConfig")
            do {
                for try await value in stream { await self.handleConfigValue(value) }
                await self.teardown()
            } catch {
                await self.teardown()
            }
        }
    }

    private func handleShellValue(_ value: CodeJSONValue) {
        switch value.t3String("kind") {
        case "snapshot":
            // 带 resolvedRepositoryIdentityRoots 的快照只刷新仓库身份，会话与项目结构以第一份为准。
            if value.field("resolvedRepositoryIdentityRoots") != nil { return }
            let snapshot = value.field("snapshot") ?? value
            rows.removeAll()
            archivedRows.removeAll()
            projectsById.removeAll()
            hasShellSnapshot = true
            for row in snapshot.t3Array("threads") {
                if let id = row.t3String("id") { rows[id] = row }
            }
            for row in snapshot.t3Array("archivedThreads") {
                if let id = row.t3String("id") { archivedRows[id] = row }
            }
            for project in snapshot.t3Array("projects") {
                if let id = project.t3String("id") { projectsById[id] = project }
            }
            notifyShellObservers()
        case "thread.updated":
            guard let row = value.field("thread"), let id = row.t3String("id") else { return }
            if value.t3String("location") == "archive" {
                rows.removeValue(forKey: id)
                archivedRows[id] = row
            } else {
                archivedRows.removeValue(forKey: id)
                rows[id] = row
            }
            emitRowUpdate(row)
            notifyShellObservers()
        case "thread.removed":
            guard let id = value.t3String("threadId") else { return }
            rows.removeValue(forKey: id)
            archivedRows.removeValue(forKey: id)
            notifyShellObservers()
        case "project.updated":
            guard let project = value.field("project"), let id = project.t3String("id") else { return }
            projectsById[id] = project
            notifyShellObservers()
        case "project.removed":
            guard let id = value.t3String("projectId") else { return }
            projectsById.removeValue(forKey: id)
            notifyShellObservers()
        case "snapshot-required":
            startShellSubscription()
        default:
            break
        }
    }

    private func handleConfigValue(_ value: CodeJSONValue) {
        if let incoming = value.field("config") {
            if config == nil || value.t3String("type") == "snapshot" {
                config = incoming
            } else {
                config = mergedConfig(base: config, incoming: incoming)
            }
            return
        }
        guard let payload = value.field("payload") else { return }
        if let settings = payload.field("settings"), var current = config?.objectValue {
            current["settings"] = settings
            config = .object(current)
            return
        }
        let providers = payload.t3Array("providers")
        guard !providers.isEmpty, var current = config?.objectValue else { return }
        var existing = current["providers"]?.arrayValue ?? []
        for update in providers {
            guard let id = update.t3String("instanceId"),
                  let index = existing.firstIndex(where: { $0.t3String("instanceId") == id }) else { continue }
            var provider = existing[index].objectValue ?? [:]
            for key in ["status", "message", "enabled", "installed", "auth", "checkedAt", "usageLimits"] {
                if let value = update.field(key) { provider[key] = value }
            }
            existing[index] = .object(provider)
        }
        current["providers"] = .array(existing)
        config = .object(current)
    }

    private func mergedConfig(base: CodeJSONValue?, incoming: CodeJSONValue) -> CodeJSONValue {
        guard var current = base?.objectValue else { return incoming }
        if let settings = incoming.field("settings") ?? incoming.field("sparseSettings") {
            current["settings"] = settings
        }
        let incomingProviders = incoming.t3Array("providers")
        if !incomingProviders.isEmpty {
            var existing = current["providers"]?.arrayValue ?? []
            for update in incomingProviders {
                guard let id = update.t3String("instanceId"),
                      let index = existing.firstIndex(where: { $0.t3String("instanceId") == id }) else {
                    existing.append(update)
                    continue
                }
                var provider = existing[index].objectValue ?? [:]
                for (key, value) in update.objectValue ?? [:] where provider[key] == nil || key == "status" {
                    provider[key] = value
                }
                existing[index] = .object(provider)
            }
            current["providers"] = .array(existing)
        }
        for (key, value) in incoming.objectValue ?? [:] where current[key] == nil {
            current[key] = value
        }
        return .object(current)
    }

    private func shellValue() -> CodeJSONValue {
        .object([
            "threads": .array(Array(rows.values)),
            "archivedThreads": .array(Array(archivedRows.values)),
            "projects": .array(Array(projectsById.values)),
        ])
    }

    private func threadRow(_ id: String) -> CodeJSONValue? {
        rows[id] ?? archivedRows[id]
    }

    // MARK: - 线程订阅

    private func ensureThread(_ threadId: String) async throws {
        if threadStreams[threadId] == nil {
            threadStreams[threadId] = ThreadStream()
            startThreadSubscription(threadId)
        }
        let deadline = Date().addingTimeInterval(25)
        while true {
            guard let state = threadStreams[threadId] else { throw T3CodeError.disconnected }
            if state.hasSnapshot { return }
            if client == nil { throw T3CodeError.disconnected }
            if Date() > deadline { throw T3CodeError.timeout }
            try await Task.sleep(nanoseconds: 150_000_000)
        }
    }

    private func startThreadSubscription(_ threadId: String) {
        let subscription = UUID()
        let task = Task { [weak self] in
            guard let self, let client = await self.client else { return }
            let stream = await client.subscribe(
                "orchestration.subscribeThread",
                payload: .object([
                    "threadId": .string(threadId),
                    "acceptBoundedSnapshot": .bool(true),
                    "acceptTextDeltas": .bool(false),
                ])
            )
            do {
                for try await value in stream { await self.handleThreadValue(threadId: threadId, value: value) }
            } catch {
                // 线程流结束（断线或线程被删）时整体重连，由上层重试。
            }
            await self.threadStreamEnded(threadId, subscription: subscription)
        }
        threadStreams[threadId]?.task = task
        threadStreams[threadId]?.subscription = subscription
    }

    private func threadStreamEnded(_ threadId: String, subscription: UUID) {
        guard let state = threadStreams[threadId], state.subscription == subscription else { return }
        threadStreams.removeValue(forKey: threadId)
        for consumer in state.consumers.values { consumer.finish(throwing: T3CodeError.disconnected) }
        for id in state.approvals.keys { approvalContexts.removeValue(forKey: id) }
    }

    private func insert(_ item: CodeJSONValue, into state: inout ThreadStream) {
        guard let id = item.t3String("id") else { return }
        let isNew = state.items[id] == nil
        state.items[id] = item
        guard isNew else { return }
        let ordinal = item.t3Int("ordinal") ?? Int.max
        if let index = state.order.firstIndex(where: { (state.items[$0]?.t3Int("ordinal") ?? Int.max) > ordinal }) {
            state.order.insert(id, at: index)
        } else {
            state.order.append(id)
        }
    }

    private func handleThreadValue(threadId: String, value: CodeJSONValue) {
        guard var state = threadStreams[threadId] else { return }
        var pending: [(String, [String: CodeJSONValue])] = []

        switch value.t3String("kind") {
        case "snapshot":
            let snapshotWrapper = value.field("snapshot")
            let projection = value.field("projection")
                ?? snapshotWrapper?.field("projection")
                ?? value
            state.projection = projection
            state.hasSnapshot = true
            state.serverSequence = max(state.serverSequence, value.t3Int("snapshotSequence") ?? 0)
            let cursor = value.t3String("historyCursor") ?? snapshotWrapper?.t3String("historyCursor")
            let hasMore = value.t3Bool("hasMoreHistory")
                ?? snapshotWrapper?.t3Bool("hasMoreHistory")
                ?? (cursor != nil)
            state.historyCursor = cursor
            state.hasMoreHistory = hasMore
            state.items.removeAll()
            state.order.removeAll()
            state.messages.removeAll()
            state.runs.removeAll()
            state.runtimeRequests.removeAll()
            for item in projection.t3Array("turnItems") { insert(item, into: &state) }
            for wrapper in projection.t3Array("visibleTurnItems") {
                if let item = wrapper.field("item") { insert(item, into: &state) }
            }
            for message in projection.t3Array("messages") {
                if let id = message.t3String("id") { state.messages[id] = message }
            }
            for run in projection.t3Array("runs") {
                if let id = run.t3String("id") { state.runs[id] = run }
            }
            for request in projection.t3Array("runtimeRequests") {
                if let id = request.t3String("id") { state.runtimeRequests[id] = request }
            }
            refreshApprovals(&state, threadId: threadId)
            state.status = statusSnapshot(threadId: threadId, state: state)
            pending.append(("timeline_sync", timelineSyncPayload(threadId: threadId, state: state)))

        case "event":
            state.serverSequence = max(state.serverSequence, value.t3Int("sequence") ?? 0)
            let event = value.field("event")
            let payload = event?.field("payload")
            switch event?.t3String("type") {
            case "turn-item.updated":
                guard let payload else { break }
                insert(payload, into: &state)
                if let entry = timelineEntry(payload, threadId: threadId, state: state) {
                    pending.append((
                        "timeline_item",
                        ["item": json(entry.item), "ordinal": .int(entry.ordinal)]
                    ))
                }
                if payload.t3String("requestId") != nil { refreshApprovals(&state, threadId: threadId) }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "message.updated":
                guard let payload, let id = payload.t3String("id") else { break }
                state.messages[id] = payload
                // 同一条用户消息同时有 message 与 turn item 两套事件，item 才是对话流的权威来源
                // （t3code packages/client-runtime/src/work-log/threadFeed.ts 只用 item），
                // 已经有对应 item 时不再单独发气泡，否则会变成两个气泡。
                let hasItem = state.items.values.contains { $0.t3String("messageId") == id }
                if payload.t3String("role") == "user", !hasItem,
                   let entry = T3Mapping.messageEntry(payload, engine: engineName(threadId: threadId, state: state)) {
                    pending.append((
                        "timeline_item",
                        ["item": json(entry.item), "ordinal": .int(entry.ordinal)]
                    ))
                }
            case "runtime-request.updated":
                guard let payload, let id = payload.t3String("id") else { break }
                state.runtimeRequests[id] = payload
                let before = Set(state.approvals.keys)
                refreshApprovals(&state, threadId: threadId)
                for (requestId, context) in state.approvals where !before.contains(requestId) {
                    pending.append(("approval_request", ["request": json(context.request)]))
                }
                for requestId in before where state.approvals[requestId] == nil {
                    pending.append(("approval_resolved", ["requestId": .string(requestId)]))
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "provider-turn.updated":
                if let payload, let id = payload.t3String("id"),
                   let index = state.projection?.t3Array("providerTurns").firstIndex(where: { $0.t3String("id") == id }),
                   var projection = state.projection?.objectValue {
                    var turns = projection["providerTurns"]?.arrayValue ?? []
                    if index < turns.count {
                        turns[index] = payload
                        projection["providerTurns"] = .array(turns)
                        state.projection = .object(projection)
                    }
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "run.updated":
                if let payload, let id = payload.t3String("id") { state.runs[id] = payload }
            case "checkpoint.captured":
                if let payload, let id = payload.t3String("id"),
                   var projection = state.projection?.objectValue {
                    var checkpoints = projection["checkpoints"]?.arrayValue ?? []
                    if let index = checkpoints.firstIndex(where: { $0.t3String("id") == id }) {
                        checkpoints[index] = payload
                    } else {
                        checkpoints.append(payload)
                    }
                    projection["checkpoints"] = .array(checkpoints)
                    state.projection = .object(projection)
                }
            case "thread.updated", "thread.metadata-updated", "thread.model-selection-updated":
                if let payload, var projection = state.projection?.objectValue {
                    projection["thread"] = payload
                    state.projection = .object(projection)
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next.title != state.status.title || next.model != state.status.model
                    || next.thinking != state.status.thinking {
                    state.status = next
                    pending.append((
                        "config_changed",
                        [
                            "title": .string(next.title),
                            "model": next.model.map(CodeJSONValue.string) ?? .null,
                            "thinkingLevel": next.thinking.map(CodeJSONValue.string) ?? .null,
                        ]
                    ))
                }
            default:
                break
            }

        default:
            break
        }

        let queue = T3Mapping.queuedRuns(runs: Array(state.runs.values), messages: state.messages)
        let signature = queue
            .map { "\($0.id)|\($0.queuePosition ?? -1)|\($0.isHeld)|\($0.text)" }
            .joined(separator: "\u{1}")
        if signature != state.queueSignature {
            state.queueSignature = signature
            pending.append(("queue_changed", ["queue": json(queue)]))
        }

        threadStreams[threadId] = state
        for id in state.approvals.keys { approvalContexts[id] = state.approvals[id] }
        for (type, data) in pending { emit(threadId: threadId, type: type, data: data) }
    }

    private func refreshApprovals(_ state: inout ThreadStream, threadId: String) {
        var itemsByRequestId: [String: CodeJSONValue] = [:]
        for item in state.items.values {
            if let requestId = item.t3String("requestId") { itemsByRequestId[requestId] = item }
        }
        var next: [String: T3Mapping.ApprovalContext] = [:]
        for request in state.runtimeRequests.values {
            guard let id = request.t3String("id"),
                  let context = T3Mapping.approval(
                      request: request,
                      item: itemsByRequestId[id],
                      threadId: threadId
                  ) else { continue }
            next[id] = context
        }
        for id in state.approvals.keys where next[id] == nil { approvalContexts.removeValue(forKey: id) }
        state.approvals = next
    }

    private func emit(threadId: String, type: String, data: [String: CodeJSONValue]) {
        guard var state = threadStreams[threadId], !state.consumers.isEmpty else { return }
        state.emitSequence += 1
        threadStreams[threadId] = state
        let event = CodeSSEEvent(
            seq: state.emitSequence,
            type: type,
            sessionId: threadId,
            sourceClient: "t3",
            timestamp: ISO8601DateFormatter().string(from: Date()),
            data: .object(data)
        )
        for consumer in state.consumers.values { consumer.yield(event) }
    }

    private func emitRowUpdate(_ row: CodeJSONValue) {
        guard let id = row.t3String("id"), var state = threadStreams[id] else { return }
        let next = statusSnapshot(threadId: id, state: state, row: row)
        guard next != state.status else { return }
        let previous = state.status
        state.status = next
        threadStreams[id] = state
        if next.running != previous.running || next.awaiting != previous.awaiting
            || next.usedTokens != previous.usedTokens || next.contextWindow != previous.contextWindow {
            emit(threadId: id, type: "status_changed", data: statusPayload(next))
        }
        if next.title != previous.title || next.model != previous.model || next.thinking != previous.thinking {
            emit(
                threadId: id,
                type: "config_changed",
                data: [
                    "title": .string(next.title),
                    "model": next.model.map(CodeJSONValue.string) ?? .null,
                    "thinkingLevel": next.thinking.map(CodeJSONValue.string) ?? .null,
                ]
            )
        }
    }

    private func statusSnapshot(
        threadId: String,
        state: ThreadStream,
        row explicitRow: CodeJSONValue? = nil
    ) -> StatusSnapshot {
        let row = explicitRow ?? threadRow(threadId)
        let thread = state.projection?.field("thread")
        let selection = row?.field("modelSelection") ?? thread?.field("modelSelection")
        let usage = T3Mapping.contextUsage(projection: state.projection)
        var snapshot = StatusSnapshot()
        snapshot.running = row.map { T3Mapping.isRunning(row: $0) } ?? false
        snapshot.awaiting = row?.field("pendingRuntimeRequest") != nil || !state.approvals.isEmpty
        snapshot.title = row?.t3String("title") ?? thread?.t3String("title") ?? ""
        snapshot.model = T3Mapping.modelFullId(selection: selection)
        snapshot.thinking = T3Mapping.thinkingLevel(
            selection: selection,
            reasoningOptionId: reasoningOptionId(selection: selection)
        )
        snapshot.usedTokens = usage.used
        snapshot.contextWindow = usage.window
        return snapshot
    }

    private func statusPayload(_ snapshot: StatusSnapshot) -> [String: CodeJSONValue] {
        var data: [String: CodeJSONValue] = [
            "running": .bool(snapshot.running),
            "awaitingApproval": .bool(snapshot.awaiting),
        ]
        if let used = snapshot.usedTokens { data["contextTokens"] = .int(used) }
        if let window = snapshot.contextWindow { data["contextWindow"] = .int(window) }
        return data
    }

    private func timelineSyncPayload(
        threadId: String,
        state: ThreadStream
    ) -> [String: CodeJSONValue] {
        var data: [String: CodeJSONValue] = [
            "timeline": json(timelineItems(threadId: threadId, state: state)),
            "approvals": json(state.approvals.values.map(\.request).sorted { $0.createdAt < $1.createdAt }),
            "hasMoreHistory": .bool(state.hasMoreHistory),
        ]
        if let cursor = state.historyCursor {
            data["historyCursor"] = .string(cursor)
        }
        if let summary = sessionSummary(threadId: threadId, state: state) {
            data["session"] = json(summary)
        }
        return data
    }

    // MARK: - 组装界面数据

    private func engineName(threadId: String, state: ThreadStream) -> String {
        let row = threadRow(threadId)
        let thread = state.projection?.field("thread")
        return row?.t3String("providerInstanceId")
            ?? thread?.t3String("providerInstanceId")
            ?? "t3"
    }

    private func timelineEntry(
        _ item: CodeJSONValue,
        threadId: String,
        state: ThreadStream
    ) -> T3Mapping.TimelineEntry? {
        let row = threadRow(threadId)
        let thread = state.projection?.field("thread")
        let selection = row?.field("modelSelection") ?? thread?.field("modelSelection")
        return T3Mapping.timelineEntry(
            item,
            model: T3Mapping.modelFullId(selection: selection),
            engine: engineName(threadId: threadId, state: state)
        )
    }

    private func timelineItems(threadId: String, state: ThreadStream) -> [CodeTimelineItem] {
        let engine = engineName(threadId: threadId, state: state)
        let ordered = state.order.compactMap { state.items[$0] }
        // T3 自己只用 turn item 构建对话流（见 t3code packages/client-runtime/src/work-log/threadFeed.ts）；
        // 再叠加 messages 会让同一条用户消息出现两个气泡。只有完全没有 item 时才回退到 messages。
        guard !ordered.isEmpty else {
            return state.messages.values
                .compactMap { T3Mapping.messageEntry($0, engine: engine)?.item }
                .sorted { $0.timestamp < $1.timestamp }
        }
        return ordered.compactMap { timelineEntry($0, threadId: threadId, state: state)?.item }
    }

    private func sessionSummary(threadId: String, state: ThreadStream?) -> CodeSessionSummary? {
        let labels = T3Mapping.providerLabels(config: config)
        let drivers = T3Mapping.providerDrivers(config: config)
        let row: CodeJSONValue
        let archived: Bool
        if let existing = rows[threadId] {
            row = existing
            archived = false
        } else if let existing = archivedRows[threadId] {
            row = existing
            archived = true
        } else if let thread = state?.projection?.field("thread") {
            var fields = thread.objectValue ?? [:]
            fields["status"] = .string("idle")
            fields["visibleItemCount"] = .int(state?.order.count ?? 0)
            row = .object(fields)
            archived = thread.t3String("archivedAt") != nil
        } else {
            return nil
        }
        let project = projectsById[row.t3String("projectId") ?? ""]
        let instanceId = row.t3String("providerInstanceId") ?? ""
        let selection = row.field("modelSelection")
        let optId = reasoningOptionId(selection: selection)
        guard var summary = T3Mapping.session(
            row: row,
            project: project,
            providerLabel: labels[instanceId],
            providerDriver: drivers[instanceId],
            reasoningOptionId: optId,
            archived: archived
        ) else { return nil }
        if let selection,
           let inst = selection.t3String("instanceId"),
           let slug = selection.t3String("model"),
           modelRecord(instanceId: inst, slug: slug) != nil,
           optId == nil {
            summary.thinkingLevel = nil
        }
        let usage = T3Mapping.contextUsage(projection: state?.projection)
        summary.contextTokens = usage.used
        summary.contextWindow = usage.window
        summary.awaitingApproval = summary.awaitingApproval || !(state?.approvals.isEmpty ?? true)
        return summary
    }

    private func buildDetail(threadId: String, state: ThreadStream) throws -> CodeSessionDetailResponse {
        guard let summary = sessionSummary(threadId: threadId, state: state) else {
            throw T3CodeError.invalidResponse
        }
        let approvals = state.approvals.values.map(\.request).sorted { $0.createdAt < $1.createdAt }
        return CodeSessionDetailResponse(
            session: summary,
            timeline: timelineItems(threadId: threadId, state: state),
            pendingApprovals: approvals,
            commands: T3Mapping.commands(config: config, provider: summary.engine),
            models: T3Mapping.models(config: config, provider: summary.engine),
            latestSeq: state.emitSequence,
            git: nil,
            hasMoreHistory: state.hasMoreHistory,
            historyCursor: state.historyCursor
        )
    }

    // MARK: - 模型选择

    private func providerExists(_ instanceId: String) -> Bool {
        config?.t3Array("providers").contains { $0.t3String("instanceId") == instanceId } ?? false
    }

    private func resolveModel(engine: String, model: String?) -> (instanceId: String, slug: String?) {
        guard let model, !model.isEmpty else { return (engine, nil) }
        if let slash = model.firstIndex(of: "/") {
            let provider = String(model[model.startIndex..<slash])
            let slug = String(model[model.index(after: slash)...])
            if providerExists(provider) { return (provider, slug) }
        }
        return (engine, model)
    }

    private func modelRecord(instanceId: String, slug: String?) -> CodeJSONValue? {
        guard let slug else { return nil }
        return config?.t3Array("providers")
            .first { $0.t3String("instanceId") == instanceId }?
            .t3Array("models")
            .first { $0.t3String("slug") == slug }
    }

    private func reasoningOptionId(selection: CodeJSONValue?) -> String? {
        guard let selection,
              let instanceId = selection.t3String("instanceId"),
              let slug = selection.t3String("model") else { return nil }
        return modelRecord(instanceId: instanceId, slug: slug)
            .flatMap { T3Mapping.reasoningDescriptor(model: $0) }?
            .t3String("id")
    }

    private func defaultModelSlug(instanceId: String) -> String? {
        let models = config?.t3Array("providers")
            .first { $0.t3String("instanceId") == instanceId }?
            .t3Array("models") ?? []
        if let preferred = models.first(where: { $0.t3Bool("isDefault") == true }) {
            return preferred.t3String("slug")
        }
        return models.first?.t3String("slug")
    }

    private func modelSelection(
        engine: String,
        model: String?,
        thinkingLevel: String?
    ) -> (instanceId: String, json: CodeJSONValue) {
        let resolved = resolveModel(engine: engine, model: model)
        let slug = resolved.slug ?? defaultModelSlug(instanceId: resolved.instanceId) ?? ""
        var options: [CodeJSONValue] = []
        if let canonical = thinkingLevel.flatMap(T3Mapping.canonicalThinkingLevel),
           let descriptor = modelRecord(instanceId: resolved.instanceId, slug: slug)
               .flatMap({ T3Mapping.reasoningDescriptor(model: $0) }),
           let option = T3Mapping.thinkingOption(canonical: canonical, descriptor: descriptor) {
            options.append(.object(["id": .string(option.id), "value": option.value]))
        }
        let json: CodeJSONValue = .object([
            "instanceId": .string(resolved.instanceId),
            "model": .string(slug),
            "options": .array(options),
        ])
        return (resolved.instanceId, json)
    }

    private func defaultRuntimeMode(provider: String) -> String {
        let supported = config?.t3Array("providers")
            .first { $0.t3String("instanceId") == provider }?
            .t3Array("supportedRuntimeModes")
            .compactMap(\.stringValue) ?? []
        let preferred = config?.field("settings")?.t3String("defaultRuntimeMode") ?? "approval-required"
        if supported.isEmpty || supported.contains(preferred) { return preferred }
        if supported.contains("approval-required") { return "approval-required" }
        return supported[0]
    }

    // MARK: - 读接口

    func fetchStatus() async throws -> (CodeHostStatus, String) {
        try await ensureConnected()
        let threads = Array(rows.values) + Array(archivedRows.values)
        let status = T3Mapping.hostStatus(
            config: config,
            label: T3Settings.label.isEmpty ? nil : T3Settings.label,
            threads: threads,
            ok: true
        )
        return (status, routeLabel)
    }

    func listSessions(engine: String, force: Bool) async throws -> CodeSessionsListResponse {
        try await ensureConnected()
        let sessions = T3Mapping.sessions(shell: shellValue(), config: config)
            .filter { engine == "all" || $0.engine == engine }
            .sorted { lhs, rhs in
                let left = lhs.pinnedAt != nil
                let right = rhs.pinnedAt != nil
                if left != right { return left }
                return lhs.updatedAt > rhs.updatedAt
            }
        return CodeSessionsListResponse(
            sessions: sessions,
            unavailableEngines: nil,
            projects: T3Mapping.projects(shell: shellValue(), sessions: sessions)
        )
    }

    /// 归档线程不在 shell 流里，单独拉一份快照。
    func archivedSessions() async throws -> [CodeSessionSummary] {
        try await ensureConnected()
        let value = try await call("orchestration.getArchivedShellSnapshot")
        let shell = CodeJSONValue.object([
            "threads": .array([]),
            "archivedThreads": value.field("threads") ?? .array([]),
            "projects": value.field("projects") ?? .array([]),
        ])
        return T3Mapping.sessions(shell: shell, config: config)
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    // MARK: - 分叉与合并

    /// 从当前进度分叉成新会话；返回新会话 id。
    func forkThread(sessionId: String) async throws -> String? {
        try await ensureConnected()
        let response = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.fork"),
                "createdBy": .string("user"),
                "creationSource": .string("web"),
                "sourceThreadId": .string(sessionId),
                "sourcePoint": .object(["type": .string("latest_stable")]),
            ])
        )
        return response.t3String("targetThreadId") ?? response.t3String("threadId") ?? response.t3String("id")
    }

    func mergeBackThread(sessionId: String, targetId: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.merge_back"),
                "createdBy": .string("user"),
                "creationSource": .string("web"),
                "sourceThreadId": .string(sessionId),
                "targetThreadId": .string(targetId),
                "sourcePoint": .object(["type": .string("latest_stable")]),
            ])
        )
    }

    // MARK: - 项目

    private func projectCommand(_ type: String, projectId: String, extra: [String: CodeJSONValue] = [:]) async throws {
        var payload: [String: CodeJSONValue] = [
            "type": .string(type),
            "commandId": .string(UUID().uuidString),
            "projectId": .string(projectId),
        ]
        for (key, value) in extra { payload[key] = value }
        _ = try await call("projects.mutate", payload: .object(payload))
    }

    func createProject(title: String, workspaceRoot: String) async throws -> String {
        try await ensureConnected()
        let id = UUID().uuidString
        try await projectCommand(
            "project.create",
            projectId: id,
            extra: [
                "title": .string(title),
                "workspaceRoot": .string(workspaceRoot),
                "createWorkspaceRootIfMissing": .bool(true),
            ]
        )
        return id
    }

    func renameProject(id: String, title: String) async throws {
        try await ensureConnected()
        try await projectCommand("project.update", projectId: id, extra: ["title": .string(title)])
    }

    func deleteProject(id: String) async throws {
        try await ensureConnected()
        try await projectCommand("project.delete", projectId: id)
    }

    /// 让 T3 搜对话标题和消息正文（本地列表里没有的旧会话也能搜到）。
    func searchThreads(query: String, limit: Int = 20) async throws -> [T3ThreadSearchMatch] {
        try await ensureConnected()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }
        let result = try await call(
            "orchestration.searchThreads",
            payload: .object([
                "query": .string(trimmed),
                "limit": .int(min(max(limit, 1), 50)),
            ])
        )
        return result.t3Array("matches").compactMap { match in
            guard let threadId = match.t3String("threadId") else { return nil }
            return T3ThreadSearchMatch(
                threadId: threadId,
                projectId: match.t3String("projectId"),
                source: match.t3String("source") ?? "assistant",
                snippet: match.t3String("snippet") ?? "",
                messageCreatedAt: match.t3String("messageCreatedAt")
            )
        }
    }

    /// 打开会话时告诉 T3「我看过了」，未读标记随之清掉。
    func visitThread(id: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.visit"),
                "threadId": .string(id),
                "visitedAt": .string(ISO8601DateFormatter().string(from: Date())),
                "opened": .bool(true),
            ])
        )
    }

    /// 置顶 / 稍后提醒 / 搞定 / 标未读。
    func organizeThread(id: String, action: String, snoozedUntil: String? = nil) async throws {
        try await ensureConnected()
        var command: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "threadId": .string(id),
        ]
        switch action {
        case "pin": command["type"] = .string("thread.pin")
        case "unpin": command["type"] = .string("thread.unpin")
        case "snooze":
            guard let snoozedUntil else { throw T3CodeError.invalidResponse }
            command["type"] = .string("thread.snooze")
            command["snoozedUntil"] = .string(snoozedUntil)
        case "unsnooze":
            command["type"] = .string("thread.unsnooze")
            command["reason"] = .string("user")
        case "settle": command["type"] = .string("thread.settle")
        case "unsettle":
            command["type"] = .string("thread.unsettle")
            command["reason"] = .string("user")
        case "mark_unread": command["type"] = .string("thread.mark-unread")
        default: throw T3CodeError.invalidResponse
        }
        _ = try await call("orchestration.dispatchCommand", payload: .object(command))
    }

    // MARK: - 消息队列

    private func queueCommand(_ type: String, sessionId: String, runId: String) async throws {
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string(type),
                "threadId": .string(sessionId),
                "runId": .string(runId),
            ])
        )
    }

    func editQueuedRun(sessionId: String, runId: String, text: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("queued-run.edit"),
                "threadId": .string(sessionId),
                "runId": .string(runId),
                "text": .string(text),
            ])
        )
    }

    func cancelQueuedRun(sessionId: String, runId: String) async throws {
        try await ensureConnected()
        try await queueCommand("queued-run.cancel", sessionId: sessionId, runId: runId)
    }

    /// beforeRunId 为空表示放到队尾。
    func reorderQueuedRun(sessionId: String, runId: String, beforeRunId: String?) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("queued-run.reorder"),
            "threadId": .string(sessionId),
            "runId": .string(runId),
        ]
        if let beforeRunId { payload["beforeRunId"] = .string(beforeRunId) }
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    /// 把排队消息提前塞进当前正在跑的回合，当插话处理。
    func promoteQueuedRun(sessionId: String, runId: String) async throws {
        try await ensureConnected()
        let target = threadStreams[sessionId]?.runs.values
            .first { $0.t3String("status") == "running" }?.t3String("id")
            ?? threadRow(sessionId)?.t3String("activeRunId")
        guard let target else { throw T3CodeError.invalidResponse }
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("queued-message.promote-to-steer"),
                "threadId": .string(sessionId),
                "queuedRunId": .string(runId),
                "targetRunId": .string(target),
            ])
        )
    }

    func resumeQueue(sessionId: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("queue.resume"),
                "threadId": .string(sessionId),
            ])
        )
    }

    func listModels(force: Bool, engine: String) async throws -> [CodeModelOption] {
        try await ensureConnected()
        return T3Mapping.models(config: config, provider: engine == "all" ? nil : engine)
    }

    func listFavoriteModels() async throws -> [CodeFavoriteModel] {
        try await ensureConnected()
        return T3Mapping.favoriteModels(config: config)
    }

    func fetchWorkspaces(browse: String?) async throws -> CodeWorkspacesResponse {
        try await ensureConnected()
        var counts: [String: Int] = [:]
        for row in rows.values {
            if let projectId = row.t3String("projectId") { counts[projectId, default: 0] += 1 }
        }
        let recent = projectsById.values.compactMap { project -> CodeWorkspaceRecent? in
            guard let root = project.t3String("workspaceRoot"), !root.isEmpty else { return nil }
            return CodeWorkspaceRecent(
                cwd: root,
                name: project.t3String("title") ?? URL(fileURLWithPath: root).lastPathComponent,
                sessionCount: counts[project.t3String("id") ?? ""] ?? 0,
                lastUpdatedAt: project.t3String("updatedAt") ?? "",
                gitBranch: nil,
                exists: true
            )
        }
        .sorted { $0.lastUpdatedAt > $1.lastUpdatedAt }

        let fallback = config?.t3String("cwd") ?? NSHomeDirectory()
        let target = browse?.trimmingCharacters(in: .whitespacesAndNewlines)
        let partial = (target?.isEmpty == false ? target! : fallback)
        let normalized = partial.hasSuffix("/") ? partial : partial + "/"
        // 配对令牌可能没有 filesystem:read，这时只给最近工作区，不让新建会话整体失败。
        guard let result = try? await call("filesystem.browse", payload: .object(["partialPath": .string(normalized)])) else {
            let node = CodeWorkspaceBrowseNode(path: partial, parentPath: nil, directories: [])
            return CodeWorkspacesResponse(recent: recent, browse: node)
        }
        let parent = result.t3String("parentPath") ?? normalized
        let directories = result.t3Array("entries").compactMap { entry -> CodeDirectoryEntry? in
            guard let fullPath = entry.t3String("fullPath"), let name = entry.t3String("name") else { return nil }
            return CodeDirectoryEntry(name: name, path: fullPath)
        }
        let node = CodeWorkspaceBrowseNode(
            path: parent,
            parentPath: parent == "/" ? nil : URL(fileURLWithPath: parent).deletingLastPathComponent().path,
            directories: directories
        )
        return CodeWorkspacesResponse(recent: recent, browse: node)
    }

    func getSessionDetail(id: String, withResources: Bool) async throws -> (CodeSessionDetailResponse, String) {
        try await ensureConnected()
        try await ensureThread(id)
        await backfillThinInitialTimeline(threadId: id)
        guard let state = threadStreams[id] else { throw T3CodeError.disconnected }
        return (try buildDetail(threadId: id, state: state), routeLabel)
    }

    /// 当有界快照里的近期工作步数很多、挤得主对话只有 1~2 条可见气泡时，自动向前多拉几页历史，避免首屏空白滑不动。
    private func backfillThinInitialTimeline(threadId: String, maxPages: Int = 3) async {
        for _ in 0..<maxPages {
            guard let state = threadStreams[threadId], state.hasMoreHistory else { break }
            let visibleCount = timelineItems(threadId: threadId, state: state).filter {
                $0.role == "user" || $0.isPrimaryAssistantText || $0.itemKind == "proposed_plan"
            }.count
            if visibleCount >= 8 { break }
            guard let (_, hasMore) = try? await loadOlderHistory(sessionId: threadId), hasMore else { break }
        }
    }

    func loadOlderHistory(sessionId: String) async throws -> (items: [CodeTimelineItem], hasMore: Bool) {
        try await ensureConnected()
        try await ensureThread(sessionId)
        guard let baseURL = activeBaseURL,
              let initialState = threadStreams[sessionId] else {
            throw T3CodeError.disconnected
        }
        guard initialState.hasMoreHistory, let cursor = initialState.historyCursor, !cursor.isEmpty else {
            return (timelineItems(threadId: sessionId, state: initialState), false)
        }
        let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
        let baseHistoryURL = baseURL.appendingPathComponent("api/orchestration/threads/\(encodedId)/history")
        guard var components = URLComponents(url: baseHistoryURL, resolvingAgainstBaseURL: false) else {
            throw T3CodeError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
        guard let requestURL = components.url else { throw T3CodeError.invalidResponse }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("2", forHTTPHeaderField: "x-t3-orchestration-protocol")
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let detail = String(data: data, encoding: .utf8) ?? ""
            throw T3CodeError.httpStatus(code, detail)
        }
        let page = try JSONDecoder().decode(CodeJSONValue.self, from: data)
        guard var state = threadStreams[sessionId] else { throw T3CodeError.disconnected }
        let beforeCount = state.items.count
        for wrapper in page.t3Array("items") {
            let rawItem = wrapper.field("item") ?? wrapper
            insert(rawItem, into: &state)
        }
        for message in page.t3Array("messages") {
            if let messageId = message.t3String("id") { state.messages[messageId] = message }
        }
        let nextCursor = page.t3String("nextCursor")
        let hasMore = page.t3Bool("hasMoreHistory") ?? (nextCursor != nil)
        let cursorStuck = nextCursor == cursor
        let madeNoProgress = state.items.count == beforeCount && nextCursor == nil
        state.historyCursor = nextCursor
        state.hasMoreHistory = hasMore && !cursorStuck && !madeNoProgress
        threadStreams[sessionId] = state
        return (timelineItems(threadId: sessionId, state: state), state.hasMoreHistory)
    }

    /// 长按预览专用：单次 RPC 拉取线程投影，不建立常驻流订阅。
    func fetchPreviewTimeline(id: String) async throws -> [CodeTimelineItem] {
        try await ensureConnected()
        if let existing = threadStreams[id], existing.hasSnapshot {
            return timelineItems(threadId: id, state: existing)
        }
        let response = try await call(
            "orchestration.getThreadProjection",
            payload: .object([
                "threadId": .string(id),
                "acceptPrunedOffWindowMessages": .bool(true),
                "omitCheckpointFiles": .bool(true),
            ])
        )
        let projection = response.field("projection") ?? response
        var state = ThreadStream()
        state.projection = projection
        state.hasSnapshot = true
        for item in projection.t3Array("turnItems") { insert(item, into: &state) }
        for wrapper in projection.t3Array("visibleTurnItems") {
            if let item = wrapper.field("item") { insert(item, into: &state) }
        }
        for message in projection.t3Array("messages") {
            if let messageId = message.t3String("id") { state.messages[messageId] = message }
        }
        return timelineItems(threadId: id, state: state)
    }

    func fetchSessionResources(id: String) async throws -> CodeSessionResourcesResponse {
        try await ensureConnected()
        let providerId = threadRow(id)?.t3String("providerInstanceId")
        let provider = config?.t3Array("providers").first { $0.t3String("instanceId") == providerId }
        return CodeSessionResourcesResponse(
            commands: T3Mapping.commands(config: config, provider: providerId),
            models: T3Mapping.models(config: config, provider: providerId),
            runtimeModes: provider?.t3Array("supportedRuntimeModes").compactMap(\.stringValue) ?? [],
            interactionModes: provider?.t3Bool("showInteractionModeToggle") == true ? ["default", "plan"] : []
        )
    }

    func setRuntimeMode(sessionId: String, mode: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.runtime-mode.set"),
                "threadId": .string(sessionId),
                "runtimeMode": .string(mode),
            ])
        )
    }

    func setInteractionMode(sessionId: String, mode: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.interaction-mode.set"),
                "threadId": .string(sessionId),
                "interactionMode": .string(mode),
            ])
        )
    }

    /// 回答智能体的问题：每个问题一个答案，多选给数组。
    func respondQuestions(
        sessionId: String,
        requestId: String,
        answers: [String: [String]]
    ) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [:]
        for (questionId, values) in answers {
            payload[questionId] = values.count == 1 ? .string(values[0]) : .array(values.map(CodeJSONValue.string))
        }
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("runtime-request.respond"),
                "threadId": .string(sessionId),
                "requestId": .string(requestId),
                "answers": .object(payload),
            ])
        )
        approvalContexts.removeValue(forKey: requestId)
    }

    /// 先不回答，把问题卡片收起来。
    func dismissQuestion(sessionId: String, requestId: String) async throws {        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.user-input.dismiss"),
                "threadId": .string(sessionId),
                "requestId": .string(requestId),
            ])
        )
        approvalContexts.removeValue(forKey: requestId)
    }

    /// 工作区改动量：列表行里的 +N −M 用它，按 cwd 取一次就够（多个会话共用同一 worktree）。
    func workingTreeStats(cwd: String) async throws -> (added: Int, removed: Int)? {
        try await ensureConnected()
        let result = try await call("vcs.refreshStatus", payload: .object(["cwd": .string(cwd)]))
        guard let tree = result.field("workingTree") else { return nil }
        return (tree.t3Int("insertions") ?? 0, tree.t3Int("deletions") ?? 0)
    }

    func fetchDiff(sessionId: String, path: String? = nil) async throws -> CodeDiffResponse {
        try await ensureConnected()
        try await ensureThread(sessionId)
        let branch = threadRow(sessionId)?.t3String("branch")
        guard let turnCount = latestCheckpointTurnCount(sessionId) else {
            return T3Mapping.diffResponse(branch: branch, value: .object([:]), path: path)
        }
        let result = try await call(
            "orchestration.getFullThreadDiff",
            payload: .object([
                "threadId": .string(sessionId),
                "toTurnCount": .int(turnCount),
            ])
        )
        return T3Mapping.diffResponse(branch: branch, value: result, path: path)
    }

    private func latestCheckpointTurnCount(_ threadId: String) -> Int? {
        threadStreams[threadId]?.projection?.t3Array("checkpoints")
            .filter { $0.t3String("status") != "stale" && $0.t3String("runId") != nil }
            .compactMap { $0.t3Int("appRunOrdinal") }
            .max()
    }

    nonisolated func streamEvents(sessionId: String, afterSeq: Int) -> AsyncThrowingStream<CodeSSEEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<CodeSSEEvent, Error>.makeStream()
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.detach(sessionId: sessionId, token: token) }
        }
        Task { await self.attach(sessionId: sessionId, token: token, afterSeq: afterSeq, continuation: continuation) }
        return stream
    }

    private func attach(
        sessionId: String,
        token: UUID,
        afterSeq: Int,
        continuation: AsyncThrowingStream<CodeSSEEvent, Error>.Continuation
    ) async {
        do {
            try await ensureConnected()
            let hadExistingStream = threadStreams[sessionId]?.hasSnapshot == true
            try await ensureThread(sessionId)
            guard var state = threadStreams[sessionId] else { throw T3CodeError.disconnected }
            state.consumers[token] = continuation
            let needsCatchUp = !hadExistingStream || afterSeq > 0 || state.emitSequence > afterSeq
            if needsCatchUp {
                state.emitSequence += 1
                let event = CodeSSEEvent(
                    seq: state.emitSequence,
                    type: "timeline_sync",
                    sessionId: sessionId,
                    sourceClient: "t3",
                    timestamp: ISO8601DateFormatter().string(from: Date()),
                    data: .object(timelineSyncPayload(threadId: sessionId, state: state))
                )
                threadStreams[sessionId] = state
                continuation.yield(event)
            } else {
                threadStreams[sessionId] = state
            }
        } catch {
            continuation.finish(throwing: mapped(error))
        }
    }

    private func detach(sessionId: String, token: UUID) {
        guard var state = threadStreams[sessionId] else { return }
        state.consumers.removeValue(forKey: token)
        if state.consumers.isEmpty {
            state.task?.cancel()
            for id in state.approvals.keys { approvalContexts.removeValue(forKey: id) }
            threadStreams.removeValue(forKey: sessionId)
        } else {
            threadStreams[sessionId] = state
        }
    }

    // MARK: - 写接口

    func createSession(
        cwd: String,
        engine: String,
        model: String?,
        thinkingLevel: String?,
        title: String?
    ) async throws -> CodeSessionDetailResponse {
        try await ensureConnected()
        let projectId = try await resolveProject(cwd: cwd)
        let selection = modelSelection(engine: engine, model: model, thinkingLevel: thinkingLevel)
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let result = try await call(
            "orchestration.launchThread",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "creationSource": .string("mobile"),
                "projectId": .string(projectId),
                "title": .string(trimmedTitle),
                "generateTitle": .bool(trimmedTitle.isEmpty),
                "modelSelection": selection.json,
                "runtimeMode": .string(defaultRuntimeMode(provider: selection.instanceId)),
                "interactionMode": .string("default"),
                "workspaceStrategy": .object(["type": .string("root")]),
            ])
        )
        guard let threadId = result.t3String("threadId") else { throw T3CodeError.invalidResponse }
        try await ensureThread(threadId)
        guard let state = threadStreams[threadId] else { throw T3CodeError.disconnected }
        return try buildDetail(threadId: threadId, state: state)
    }

    private func resolveProject(cwd: String) async throws -> String {
        let root = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        if let existing = projectsById.values.first(where: {
            ($0.t3String("workspaceRoot") ?? "").caseInsensitiveCompare(root) == .orderedSame
        }), let id = existing.t3String("id") {
            return id
        }
        let projectId = UUID().uuidString
        let title = URL(fileURLWithPath: root).lastPathComponent
        _ = try await call(
            "projects.mutate",
            payload: .object([
                "type": .string("project.create"),
                "commandId": .string(UUID().uuidString),
                "projectId": .string(projectId),
                "title": .string(title),
                "workspaceRoot": .string(root),
            ])
        )
        projectsById[projectId] = .object([
            "id": .string(projectId),
            "title": .string(title),
            "workspaceRoot": .string(root),
            "updatedAt": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        return projectId
    }

    func sendMessage(
        sessionId: String,
        text: String,
        mode: String,
        attachments: [CodeAttachmentUpload]
    ) async throws {
        try await ensureConnected()
        guard let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
        var uploaded: [CodeJSONValue] = []
        for attachment in attachments {
            uploaded.append(try await upload(attachment, baseURL: baseURL))
        }
        let row = threadRow(sessionId)
        let running = row.map { T3Mapping.isRunning(row: $0) } ?? false
        let steer = mode == "steer"
        var payload: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("message.dispatch"),
            "createdBy": .string("user"),
            "creationSource": .string("mobile"),
            "threadId": .string(sessionId),
            "messageId": .string(UUID().uuidString),
            "text": .string(text),
            "attachments": .array(uploaded),
            "dispatchMode": .object([
                "type": .string(running && !steer ? "queue_after_active" : "start_immediately"),
            ]),
        ]
        if steer { payload["deliveryIntent"] = .string("steer") }
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    private func upload(_ attachment: CodeAttachmentUpload, baseURL: URL) async throws -> CodeJSONValue {
        guard let data = Data(base64Encoded: attachment.dataBase64) else { throw T3CodeError.invalidResponse }
        let isImage = attachment.kind == "image"
        let result = try await call(
            "attachments.createUploadUrl",
            payload: .object([
                "type": .string(isImage ? "image" : "file"),
                "name": .string(attachment.name),
                "mimeType": .string(attachment.mimeType),
                "sizeBytes": .int(data.count),
            ])
        )
        guard let attachmentId = result.t3String("attachmentId"),
              let relativeURL = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        let path = relativeURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.setValue(attachment.mimeType, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3CodeError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "附件上传失败")
        }
        return .object([
            "type": .string(isImage ? "image" : "file"),
            "id": .string(attachmentId),
            "name": .string(attachment.name),
            "mimeType": .string(attachment.mimeType),
            "sizeBytes": .int(data.count),
        ])
    }

    // MARK: - 定时任务

    func scheduledTasks() async throws -> [CodeScheduledTask] {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        do {
            for try await value in await client.subscribe("scheduledTasks.subscribe") {
                return value.t3Array("tasks").compactMap { T3Mapping.scheduledTask($0) }
            }
        } catch {
            throw mapped(error)
        }
        return []
    }

    func setScheduledTask(id: String, enabled: Bool) async throws {
        _ = try await call("scheduledTasks.setEnabled", payload: .object([
            "id": .string(id),
            "enabled": .bool(enabled),
        ]))
    }

    func deleteScheduledTask(id: String) async throws {
        _ = try await call("scheduledTasks.delete", payload: .object(["id": .string(id)]))
    }

    func runScheduledTaskNow(id: String) async throws {
        _ = try await call("scheduledTasks.runNow", payload: .object(["id": .string(id)]))
    }

    /// 取项目 favicon：先 `assets.createUrl` 换成签名 URL，再带 token 下载原图。
    func projectFaviconData(workspaceRoot: String, faviconPath: String?) async throws -> Data {
        try await ensureConnected()
        guard let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
        var resource: [String: CodeJSONValue] = [
            "_tag": .string("project-favicon"),
            "cwd": .string(workspaceRoot),
        ]
        if let faviconPath, !faviconPath.isEmpty {
            resource["path"] = .string(faviconPath)
        }
        let result = try await call(
            "assets.createUrl",
            payload: .object(["resource": .object(resource)])
        )
        guard let relative = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        let path = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3CodeError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "项目图标下载失败")
        }
        return data
    }

    /// 取附件内容：先用 `assets.createUrl` 换成签名 URL，再带 token 下载字节。
    func attachmentData(attachmentId: String) async throws -> Data {
        try await ensureConnected()
        guard let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
        let result = try await call(
            "assets.createUrl",
            payload: .object([
                "resource": .object([
                    "_tag": .string("attachment"),
                    "attachmentId": .string(attachmentId),
                ]),
            ])
        )
        guard let relative = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        let path = relative.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3CodeError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "附件下载失败")
        }
        return data
    }

    #if DEBUG
    /// 自检：上传一张 1px PNG，再用 assets.createUrl 下回来，最后删掉。
    func debugAttachmentRoundTrip() async {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==") ?? Data()
        let testUpload = CodeAttachmentUpload(
            kind: "image",
            name: "tokenboard-test.png",
            mimeType: "image/png",
            dataBase64: png.base64EncodedString()
        )
        do {
            try await ensureConnected()
            guard let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
            let row = try await upload(testUpload, baseURL: baseURL)
            guard let id = row.t3String("id") else { throw T3CodeError.invalidResponse }
            let data = try await attachmentData(attachmentId: id)
            print("tokenboard.attach.ok bytes=\(data.count) id=\(id)")
            _ = try? await call("attachments.delete", payload: .object(["attachmentId": .string(id)]))
        } catch {
            print("tokenboard.attach.fail \(error)")
        }
    }
    #endif

    func forceStop(sessionId: String) async throws {
        try await ensureConnected()
        let row = threadRow(sessionId)
        var payload: [String: CodeJSONValue] = [
            "threadId": .string(sessionId),
        ]
        if let runId = row?.t3String("activeRunId") ?? row?.t3String("latestRunId") {
            payload["runId"] = .string(runId)
        }
        _ = try await call("orchestration.forceStopThread", payload: .object(payload))
    }

    func abort(sessionId: String) async throws {
        try await ensureConnected()
        let row = threadRow(sessionId)
        if let runId = row?.t3String("activeRunId") ?? row?.t3String("latestRunId") {
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("run.interrupt"),
                    "threadId": .string(sessionId),
                    "runId": .string(runId),
                ])
            )
        } else {
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("thread.stop"),
                    "threadId": .string(sessionId),
                ])
            )
        }
    }

    func respondApproval(
        sessionId: String,
        requestId: String,
        confirmed: Bool?,
        value: String?,
        cancelled: Bool
    ) async throws {
        try await ensureConnected()
        let context = approvalContexts[requestId]
        var command: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("runtime-request.respond"),
            "threadId": .string(sessionId),
            "requestId": .string(requestId),
        ]
        if cancelled {
            command["decision"] = .string("cancel")
        } else if let context, context.kind == "user_input", let questionId = context.questionId {
            let answer = value.flatMap { context.answerValues[$0] ?? $0 } ?? ""
            command["answers"] = .object([questionId: .string(answer)])
        } else if let confirmed {
            command["decision"] = .string(confirmed ? "accept" : "decline")
        } else if let value {
            command["decision"] = .string(context?.decisions[value] ?? "accept")
        } else {
            command["decision"] = .string("decline")
        }
        _ = try await call("orchestration.dispatchCommand", payload: .object(command))
        approvalContexts.removeValue(forKey: requestId)
    }

    func updateConfig(
        sessionId: String,
        model: String? = nil,
        thinkingLevel: String? = nil,
        title: String? = nil
    ) async throws {
        try await ensureConnected()
        if let title, !title.isEmpty {
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("thread.metadata.update"),
                    "threadId": .string(sessionId),
                    "title": .string(title),
                ])
            )
        }
        guard model != nil || thinkingLevel != nil else { return }
        let row = threadRow(sessionId)
        let current = row?.field("modelSelection")
        let instanceId = current?.t3String("instanceId") ?? row?.t3String("providerInstanceId") ?? "pi"
        let resolvedThinking: String?
        if let thinkingLevel {
            resolvedThinking = thinkingLevel.isEmpty ? nil : thinkingLevel
        } else {
            resolvedThinking = T3Mapping.thinkingLevel(
                selection: current,
                reasoningOptionId: reasoningOptionId(selection: current)
            )
        }
        let selection = modelSelection(
            engine: instanceId,
            model: model ?? current?.t3String("model"),
            thinkingLevel: resolvedThinking
        )
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.model-selection.set"),
                "threadId": .string(sessionId),
                "modelSelection": selection.json,
            ])
        )
    }

    func manageSession(id: String, action: String) async throws {
        try await ensureConnected()
        let type: String
        switch action {
        case "archive": type = "thread.archive"
        case "restore", "unarchive": type = "thread.unarchive"
        default: type = "thread.delete"
        }
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string(type),
                "threadId": .string(id),
            ])
        )
        if type == "thread.delete" {
            rows.removeValue(forKey: id)
            archivedRows.removeValue(forKey: id)
        }
    }
}

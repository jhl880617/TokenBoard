import Foundation
import Network

enum T3CodeError: LocalizedError, Sendable {
    case notConfigured
    case missingToken
    case httpStatus(Int, String)
    case invalidResponse
    case disconnected
    case timeout
    case modelUnavailable
    case reasoningUnavailable
    case invalidApproval
    case approvalFeedbackUnavailable
    case approvalReplyUnconfirmed
    case scheduledTaskChanged
    case scheduledTaskApprovalUnavailable
    case queueChanged
    case queueBusy

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未连接 T3，请前往「设置 → 连接」完成配对。"
        case .missingToken:
            return "缺少 T3 访问令牌，请重新配对。"
        case .httpStatus(let code, let detail):
            return T3ClientError.sanitizedHTTPMessage(code: code, detail: detail)
        case .invalidResponse:
            return "T3 返回格式异常"
        case .disconnected:
            return "T3 连接已断开，正在重连。"
        case .invalidApproval: return "审批或提问已变更或不可用，请刷新后重试。"
        case .approvalFeedbackUnavailable: return "这条审批不支持附带反馈，或只有拒绝时可以附带反馈。"
        case .approvalReplyUnconfirmed: return "上一次提交还未确认，请先刷新 T3 的状态。"
        case .scheduledTaskChanged: return "任务已在其他设备更改或删除，请刷新后重新编辑。"
        case .scheduledTaskApprovalUnavailable: return "这个模型不支持需要审批的定时任务。"
        case .queueChanged: return "消息队列已变更，请从当前列表重新选择。"
        case .queueBusy: return "上一项队列操作还在同步，请稍后再试。"
        case .modelUnavailable:
            return "当前模型已隐藏或不可用，请重新选择模型。"
        case .reasoningUnavailable:
            return "这个模型的思考档位已变更，请刷新后重新选择。"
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
    case noNetwork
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

/// T3 推送的「建议下一条提示词」。
struct CodePromptSuggestion: Sendable, Equatable {
    let runId: String
    let text: String

    /// 过滤模型在「无明确后续」指令下返回的空占位文案（如 `(无)`、`无`、`none`、`n/a` 等）。
    static func normalizedText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let unwrapped = trimmed
            .trimmingCharacters(in: CharacterSet(charactersIn: "()（）[]【】\"'“”‘’`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。.,!！?？;；:：…-—~"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let placeholders: Set<String> = [
            "", "无", "暂无", "没有", "无建议", "暂无建议", "无需回复", "无需跟进",
            "none", "nothing", "n/a", "na", "null", "nil", "no follow-up", "no followup",
        ]
        guard !placeholders.contains(unwrapped) else { return nil }
        guard unwrapped.unicodeScalars.contains(where: { CharacterSet.alphanumerics.contains($0) }) else {
            return nil
        }
        return trimmed
    }
}

/// T3 推送的运行中命令实时输出片段。
struct CodeCommandOutputChunk: Sendable, Equatable {
    let kind: String // "replace" | "append"
    let text: String
    let truncated: Bool
    let running: Bool
}

private final class T3UploadProgress: NSObject, URLSessionTaskDelegate, Sendable {
    let report: @Sendable (Int) -> Void
    init(_ report: @escaping @Sendable (Int) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend total: Int64) {
        guard total > 0 else { return }
        let percent = min(100, totalBytesSent * 100 / total)
        if percent != (totalBytesSent - bytesSent) * 100 / total { report(Int(percent)) }
    }

    // 上传地址只允许配对的同源端点，不跟随隧道登录页或跨域跳转。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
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
        var modelOptions: [String: CodeJSONValue]? = nil
        var instanceID: String?
        var runtimeMode: String?
        var interactionMode: String?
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
        var plans: [String: CodeJSONValue] = [:]
        var acceptsTextDeltas = true
        var snapshotRevision = UUID()
        var runs: [String: CodeJSONValue] = [:]
        var runtimeRequests: [String: CodeJSONValue] = [:]
        var runtimeItems = T3RuntimeItemIndex()
        var asyncAnswers = T3AsyncAnswerIndex()
        var approvals: [String: T3Mapping.ApprovalContext] = [:]
        var consumers: [UUID: AsyncThrowingStream<CodeSSEEvent, Error>.Continuation] = [:]
        var serverSequence = 0
        var emitSequence = 0
        var hasSnapshot = false
        var needsInitialSync = false
        var historyCursor: String? = nil
        var hasMoreHistory = false
        var status = StatusSnapshot()
        var queuedMessageIDs: Set<String> = []
        var queuedRuns: [CodeQueuedRun] = []
        var userItemByMessageID: [String: String] = [:]
    }

    private struct HistoryDownloadKey: Hashable {
        let subscription: UUID
        let snapshotRevision: UUID
        let cursor: String
    }

    private struct HistoryDownload {
        let id: UUID
        let task: Task<CodeJSONValue, Error>
    }

    private var historyDownloads: [HistoryDownloadKey: HistoryDownload] = [:]
    private var queueOperations: [String: UUID] = [:]
    private var queueReceipts: [String: (subscription: UUID, sequence: Int)] = [:]
    private var bulkTriageInProgress = false

    /// 短连接 HTTP 会话：用于票据竞速、附件下载与历史分页，避免死连接长时间阻塞。
    private static func makeHTTPSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 20
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }

    /// 长连接 WebSocket 会话：绝不设 15s 的 timeoutIntervalForResource，防止 5G / 隧道长连被系统定时强杀。
    private static func makeWebSocketSession() -> URLSession {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60 * 60 * 24 * 7
        configuration.waitsForConnectivity = false
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }

    private let uploadSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 1800
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        config.allowsCellularAccess = true
        return URLSession(configuration: config)
    }()

    private var session: URLSession = T3CodeBackend.makeHTTPSession()
    private var wsSession: URLSession = T3CodeBackend.makeWebSocketSession()
    private var isInBackground = false
    private var backgroundedAt: Date?
    private var isNetworkSatisfied = true
    private var isOnCellularOnly = false

    private var client: T3Client?
    private var activeBaseURL: URL?
    private var activeHostKey: String?
    private var shellTask: Task<Void, Never>?
    private var shellRepairTask: Task<Void, Never>?
    private var shellSubscription = UUID()
    private var shellCursor = T3ShellCursor()
    private var shellResumeSupported = false
    private var shellBaselineIsAuthoritative = false
    private var activeShellCredential: Data?
    private var recentShell: RecentShell?
    private var recentShellExpiry: Task<Void, Never>?

    private struct RecentShell: Sendable {
        let id: UUID
        let origin: T3ShellResumeOrigin
        let expiresAt: ContinuousClock.Instant
        let replay: T3ShellReplay
    }

    private var configTask: Task<Void, Never>?
    private var connecting: Task<Void, Error>?
    private var shellPresentationCache = T3ShellPresentationCache()
    private var rows: [String: CodeJSONValue] = [:] {
        didSet { shellPresentationCache.invalidate() }
    }
    private var archivedRows: [String: CodeJSONValue] = [:] {
        didSet { shellPresentationCache.invalidate() }
    }
    private var projectsById: [String: CodeJSONValue] = [:] {
        didSet { shellPresentationCache.invalidate() }
    }
    private var hasShellSnapshot = false
    private var configDeadline = ContinuousClock.now
    private var config: CodeJSONValue? {
        didSet {
            cachedCatalog = nil
            shellPresentationCache.invalidate()
        }
    }
    private var cachedCatalog: CodeModelCatalog?
    private var catalog: CodeModelCatalog? {
        if let cachedCatalog { return cachedCatalog }
        guard let config else { return nil }
        let value = T3Mapping.modelCatalog(config: config)
        cachedCatalog = value
        return value
    }
    private var threadStreams: [String: ThreadStream] = [:]
    private var runtimeReplies = T3RuntimeReplyBook()
    private var runtimeRepliesHost: String?
    private var shellConsumers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var usageAccountsConsumers: [UUID: AsyncStream<[ProviderAccount]>.Continuation] = [:]
    private var routeFailures: [String: String] = [:]
    private var lastConnectError: String?
    private var linkPhase: CodeLinkPhase = .offline
    private var linkConsumers: [UUID: AsyncStream<CodeLinkPhase>.Continuation] = [:]
    private var retryTimer: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var consecutiveFailures = 0
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "tokenboard.t3-network-path")
    private var isMonitoringPath = false
    private var lastPathSignature: String?
    private var focusedThread: String?
    private var callsInFlight = 0
    private var routeHistory: [String: RouteHistory] = [:]
    private struct RouteHistory {
        var latency: Double = 0.4
        var reliability: Double = 1
        var score: Double { latency + (1 - reliability) * 3 }
    }
    private var configWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var threadWaiters: [String: [CheckedContinuation<Void, Error>]] = [:]

    private var routeLabel: String {
        guard let activeBaseURL else { return "未连接" }
        return ConnectionSettings.routeLabel(for: activeBaseURL.absoluteString)
    }

    /// 实时订阅主机/会话列表变更事件（供 Code 列表页自动刷新运行状态、审批与新会话）。
    nonisolated func observeShellUpdates() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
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

    /// 实时订阅 T3 服务端推送的 CLI 额度窗口变化（供 T3UsageStore 自动同步最新额度）。
    nonisolated func observeUsageAccounts() -> AsyncStream<[ProviderAccount]> {
        let (stream, continuation) = AsyncStream<[ProviderAccount]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let token = UUID()
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeUsageAccountsObserver(token: token) }
        }
        Task { await self.addUsageAccountsObserver(token: token, continuation: continuation) }
        return stream
    }

    private func addUsageAccountsObserver(token: UUID, continuation: AsyncStream<[ProviderAccount]>.Continuation) {
        usageAccountsConsumers[token] = continuation
        if config?.field("providers")?.arrayValue != nil {
            continuation.yield(T3Mapping.usageLimitAccounts(config: config))
        }
    }

    func usageConfiguration() async throws -> CodeJSONValue {
        try await ensureConnected()
        await waitForInitialConfig()
        guard let config, config.field("providers")?.arrayValue != nil else { throw T3CodeError.disconnected }
        return config
    }

    func usagePricingSettings() async throws -> T3UsagePricingSettings {
        let config = try await usageConfiguration()
        return T3UsagePricingSettings(config: config, canEdit: T3Settings.scopes.contains("settings:write"))
    }

    /// 只提交本次改动的模型价格/映射；值为 nil 时向 T3 发送 null 删除对应条目。
    func updateUsagePricing(
        priceChanges: [String: T3UsagePriceOverride?],
        aliasChanges: [String: String?]
    ) async throws -> T3UsagePricingSettings {
        guard !priceChanges.isEmpty || !aliasChanges.isEmpty else {
            return try await usagePricingSettings()
        }
        try await ensureConnected()
        await waitForInitialConfig()
        guard let currentClient = client, config != nil else { throw T3CodeError.disconnected }
        var patch: [String: CodeJSONValue] = [:]
        if !priceChanges.isEmpty {
            var values: [String: CodeJSONValue] = [:]
            for (model, override) in priceChanges { values[model] = override?.jsonValue ?? .null }
            patch["usagePriceOverrides"] = .object(values)
        }
        if !aliasChanges.isEmpty {
            var values: [String: CodeJSONValue] = [:]
            for (model, target) in aliasChanges { values[model] = target.map(CodeJSONValue.string) ?? .null }
            patch["usageModelAliases"] = .object(values)
        }
        let response = try await call("server.updateSettings", payload: .object(["patch": .object(patch)]))
        guard client === currentClient, var current = config?.objectValue else { throw T3CodeError.disconnected }
        let updatedSettings = response.field("settings") ?? response
        var fields = config.flatMap(T3Mapping.settings)?.objectValue ?? [:]
        if let overrides = updatedSettings.field("usagePriceOverrides") {
            fields["usagePriceOverrides"] = overrides
        }
        if let aliases = updatedSettings.field("usageModelAliases") {
            fields["usageModelAliases"] = aliases
        }
        current["settings"] = .object(fields)
        config = .object(current)
        notifyShellObservers()
        return T3UsagePricingSettings(config: .object(current), canEdit: T3Settings.scopes.contains("settings:write"))
    }

    private func removeUsageAccountsObserver(token: UUID) {
        usageAccountsConsumers.removeValue(forKey: token)
    }

    private func notifyUsageAccountsObservers() {
        guard !usageAccountsConsumers.isEmpty, config?.field("providers")?.arrayValue != nil else { return }
        let accounts = T3Mapping.usageLimitAccounts(config: config)
        for continuation in usageAccountsConsumers.values {
            continuation.yield(accounts)
        }
    }

    /// 退入后台时暂停重连退避并取消在途冷连接，避免挂起期间把退避拖到 30 秒或遗留半死连接任务。
    func handleDidEnterBackground() {
        isInBackground = true
        backgroundedAt = Date()
        if connecting != nil, client != nil {
            cancelHandover()
        } else if connecting != nil || retryTimer != nil {
            teardown()
            setPhase(.offline)
        }
    }

    /// 后台长挂起、切网或重连失败后重建双 URLSession，彻底丢弃 iOS 连接池里已失效的半开 TCP/QUIC 套接字。
    private func recycleURLSession() {
        session.invalidateAndCancel()
        session = Self.makeHTTPSession()
        wsSession.invalidateAndCancel()
        wsSession = Self.makeWebSocketSession()
    }

    /// 前台唤醒时探活；若底层已断则刷新 URLSession 连接池并立刻发起重连（零退避）。
    func verifyConnectionOnForeground() async {
        isInBackground = false
        let awayDuration = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        startPathMonitorIfNeeded()

        guard isNetworkSatisfied else { return }
        if let connecting {
            _ = try? await connecting.value
            return
        }

        if let current = client {
            // 对齐 T3 EnvironmentSupervisor：长后台快收半死连接（LAN 1.5s / 远程 3.0s）；正常切回 LAN 3.0s、隧道/远程 15.0s。
            let isLocalRoute = activeBaseURL.map { T3Route(url: $0.absoluteString, origin: .discovered).isLAN } ?? false
            let probeTimeout: TimeInterval
            if awayDuration >= 30 {
                probeTimeout = isLocalRoute ? 1.5 : 3.0
            } else {
                probeTimeout = (isLocalRoute && !isOnCellularOnly) ? 3.0 : 15.0
            }
            let alive = await current.probeConnection(timeoutSeconds: probeTimeout)
            if !alive, client === current, !isInBackground {
                recycleURLSession()
                handleUnexpectedDrop(for: current)
            }
        } else if T3Settings.isConfigured {
            restartConnection()
            _ = try? await ensureConnected()
        }
    }

    /// Reads the same indexed snapshot used by manual refresh, bound to the current pairing.
    func currentCachedShellSnapshot() -> (
        presentation: T3ShellPresentation,
        route: String,
        catalog: CodeModelCatalog?,
        autoResumeLimitedThreads: Bool,
        promptSuggestionsEnabled: Bool
    )? {
        guard client != nil, activeHostKey == pairedHostKey, hasShellSnapshot else { return nil }
        return (
            indexedShell(),
            routeLabel,
            catalog,
            T3Mapping.autoResumeLimitedThreads(config: config),
            currentPromptSuggestionsEnabled()
        )
    }

    private func indexedShell() -> T3ShellPresentation {
        let label = T3Settings.label
        return shellPresentationCache.read(label: label, config: config) { shellValue() }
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
        startPathMonitorIfNeeded()
    }

    private func removeLinkObserver(token: UUID) {
        linkConsumers.removeValue(forKey: token)
    }

    private func setPhase(_ next: CodeLinkPhase) {
        guard linkPhase != next else { return }
        linkPhase = next
        for continuation in linkConsumers.values { continuation.yield(next) }
    }

    private func startPathMonitorIfNeeded() {
        guard !isMonitoringPath else { return }
        isMonitoringPath = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            let hasWifi = path.usesInterfaceType(.wifi)
            let hasCellular = path.usesInterfaceType(.cellular)
            let hasWired = path.usesInterfaceType(.wiredEthernet)
            let cellularOnly = satisfied && hasCellular && !hasWifi && !hasWired
            let signature = "\(path.status)|\(hasWifi)|\(hasCellular)|\(hasWired)"
            Task {
                await self?.handleNetworkPathChange(
                    signature: signature,
                    satisfied: satisfied,
                    cellularOnly: cellularOnly
                )
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    func handleNetworkPathChange(signature: String, satisfied: Bool, cellularOnly: Bool) async {
        isNetworkSatisfied = satisfied
        isOnCellularOnly = cellularOnly
        let previous = lastPathSignature
        lastPathSignature = signature
        guard previous != signature, T3Settings.isConfigured else { return }
        if !satisfied {
            teardown()
            setPhase(.noNetwork)
            return
        }
        guard previous != nil, !isInBackground else { return }
        if let current = client, linkPhase.isConnected {
            // 新路径建连与旧线路探活并行。旧链路先确认健康则撤销候选，期间仍可操作。
            cancelHandover()
            let expected = generation
            connecting = Task { try await self.runAttempt(expected) }
            // 对齐 T3 EnvironmentSupervisor network-changed 探测：LAN 3.0s，隧道/远程 15.0s。
            let isLocalRoute = activeBaseURL.map { T3Route(url: $0.absoluteString, origin: .discovered).isLAN } ?? false
            let alive = await current.probeConnection(timeoutSeconds: (isLocalRoute && !cellularOnly) ? 3.0 : 15.0)
            guard generation == expected, client === current, !isInBackground else { return }
            if alive {
                cancelHandover()
            } else {
                handleUnexpectedDrop(for: current)
            }
            return
        }
        restartConnection()
        _ = try? await ensureConnected()
    }

    private func cancelHandover() {
        generation &+= 1
        connecting?.cancel()
        connecting = nil
    }

    /// 切网时旧连接先掉线，交给已启动的候选任务接管。
    private func handleUnexpectedDrop(for droppedClient: T3Client) {
        guard client === droppedClient else { return }
        rememberRecentShell()
        clearTransport(keepRecentShell: true)
        if connecting != nil {
            setPhase(.reconnecting(attempt: 1))
            return
        }
        notifyShellObservers()
        guard isNetworkSatisfied, !isInBackground else {
            setPhase(isNetworkSatisfied ? .offline : .noNetwork)
            return
        }
        scheduleRetry(after: 0)
    }

    private func isRetryableError(_ error: Error) -> Bool {
        if let codeError = error as? T3CodeError {
            switch codeError {
            case .notConfigured, .missingToken:
                return false
            case .httpStatus(let code, _) where code == 401 || code == 403:
                return false
            default:
                return true
            }
        }
        if let clientError = error as? T3ClientError {
            switch clientError {
            case .unsupportedProtocol:
                return false
            case .httpStatus(let code, _) where code == 401 || code == 403:
                return false
            default:
                return true
            }
        }
        return true
    }

    /// 定时器只负责唤醒。所有入口共用一个建连任务，旧定时器不能清除新任务。
    private func scheduleRetry(after delay: Double) {
        guard retryTimer == nil, !isInBackground, isNetworkSatisfied else { return }
        setPhase(.reconnecting(attempt: consecutiveFailures + 1))
        let expected = generation
        retryTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            await self?.retryIfCurrent(expected)
        }
    }

    private func retryIfCurrent(_ expected: UInt64) async {
        guard generation == expected, !Task.isCancelled else { return }
        retryTimer = nil
        _ = try? await ensureConnected()
    }

    func resetRoutePreference() async {
        focusedThread = nil
        routeHistory.removeAll()
        teardown()
        setPhase(.offline)
    }

    private func ensureConnected() async throws {
        startPathMonitorIfNeeded()
        if client != nil, activeHostKey != pairedHostKey { restartConnection() }
        if client != nil, hasShellSnapshot, linkPhase.isConnected { return }
        if let connecting { return try await connecting.value }
        // 普通刷新不能绕过退避，手动重试和网络恢复会先撤销定时器。
        guard retryTimer == nil, !isInBackground, isNetworkSatisfied else {
            throw T3CodeError.disconnected
        }
        generation &+= 1
        let expected = generation
        let task = Task { try await self.runAttempt(expected) }
        connecting = task
        try await task.value
    }

    private func runAttempt(_ expected: UInt64) async throws {
        guard generation == expected else { throw CancellationError() }
        do {
            try await connectNow(attempt: consecutiveFailures + 1)
            guard generation == expected, client != nil, hasShellSnapshot else {
                throw T3CodeError.disconnected
            }
            connecting = nil
            consecutiveFailures = 0
            lastConnectError = nil
            setPhase(.connected)
            notifyShellObservers()
        } catch {
            guard generation == expected else { throw CancellationError() }
            connecting = nil
            // 候选失败不能破坏仍可用的原连接。
            if client != nil, hasShellSnapshot, linkPhase.isConnected { return }
            let failure = mapped(error)
            lastConnectError = failure.localizedDescription
            if !isNetworkSatisfied {
                setPhase(.noNetwork)
            } else if isInBackground {
                setPhase(.offline)
            } else if !isRetryableError(failure) {
                forgetRecentShell()
                setPhase(.failed(failure.localizedDescription))
            } else {
                consecutiveFailures += 1
                if consecutiveFailures.isMultiple(of: 3) {
                    clearTransport()
                    routeFailures.removeAll()
                    recycleURLSession()
                } else {
                    wsSession.invalidateAndCancel()
                    wsSession = Self.makeWebSocketSession()
                }
                let delays = [0.6, 1.2, 2.0, 3.0, 5.0]
                scheduleRetry(after: delays[min(consecutiveFailures - 1, delays.count - 1)])
            }
            throw failure
        }
    }

    private func connectNow(attempt: Int = 1) async throws {
        let host = pairedHostKey
        let allCandidates = T3Settings.candidateURLs
        guard !allCandidates.isEmpty else {
            setPhase(.offline)
            throw T3CodeError.notConfigured
        }
        guard isNetworkSatisfied else {
            setPhase(.noNetwork)
            throw T3CodeError.disconnected
        }
        let token: String
        do {
            token = try T3Settings.token()
        } catch {
            setPhase(.failed(T3CodeError.missingToken.localizedDescription))
            throw T3CodeError.missingToken
        }

        // 纯蜂窝网络下优先直连非局域网（隧道）线路，避免局域网/mDNS 无谓占用连接或触发权限弹窗。
        let candidates: [String]
        if isOnCellularOnly {
            let remoteOnly = allCandidates.filter { !T3Route(url: $0, origin: .discovered).isLAN }
            candidates = remoteOnly.isEmpty ? allCandidates : remoteOnly
        } else {
            candidates = allCandidates
        }

        if client == nil, !linkPhase.isBusy { setPhase(.connecting) }
        let start = ContinuousClock.now
        let credential = T3Mapping.shellCredentialIdentity(token)
        let ready = try await raceRoutes(candidates, token: token, host: host, credential: credential,
                                         attempt: attempt)
        let winner = ready.client
        await winner.onUnexpectedDrop { [weak self, weak winner] in
            guard let winner else { return }
            Task { await self?.handleUnexpectedDrop(for: winner) }
        }
        guard !Task.isCancelled, host == pairedHostKey, (try? T3Settings.token()) == token else {
            await winner.disconnect()
            throw CancellationError()
        }
        if client != nil {
            // 不打断已经提交、还在等待确认的操作。
            guard callsInFlight == 0 else {
                await winner.disconnect()
                return
            }
            setPhase(.reconnecting(attempt: 1))
            clearTransport()
        }
        client = winner
        activeBaseURL = ready.url
        activeHostKey = host
        activeShellCredential = credential
        shellResumeSupported = ready.resumedShell
        forgetRecentShell()
        routeFailures[ready.url.absoluteString] = nil
        handleShellValue(ready.snapshot, from: winner)
        startShellSubscription(on: winner, existing: ready.shell)
        startConfigSubscription(on: winner, stream: ready.config)
        if let (id, stream) = ready.thread {
            if focusedThread == id {
                threadStreams[id] = ThreadStream(needsInitialSync: true)
                startThreadSubscription(id, existing: stream.stream)
            } else {
                Task { await winner.cancelSubscription(stream) }
            }
        }
        T3Client.logTiming("建连至可用列表", since: start)
        T3Settings.lastGoodURL = ready.url.absoluteString
        let bgSession = session, url = ready.url
        Task { [weak self, weak winner] in
            guard let descriptor = try? await T3Client.fetchDescriptor(baseURL: url, session: bgSession),
                  !descriptor.serverVersion.isEmpty, let winner, await self?.client === winner else { return }
            T3Settings.saveServerVersion(descriptor.serverVersion)
        }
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

    /// 手动重试跳过退避，重新竞速所有可用线路。
    func reconnect() async -> T3ConnectionSnapshot {
        restartConnection()
        _ = try? await ensureConnected()
        return connectionSnapshot()
    }

    private typealias Feed = AsyncThrowingStream<CodeJSONValue, Error>

    private struct ReadyRoute: Sendable {
        let url: URL
        let client: T3Client
        let shell: Feed
        let snapshot: CodeJSONValue
        let resumedShell: Bool
        let config: Feed
        let thread: (String, T3Client.Subscription)?
    }

    /// 各候选仅做只读订阅。快照前的增量不能作为可用依据，胜出后沿用同一条流。
    private static func prepareRoute(_ url: URL, token: String, http: URLSession, sockets: URLSession,
                                     focused: String?, attempt: Int, recent: RecentShell?) async throws -> ReadyRoute {
        let start = ContinuousClock.now
        let ticket = try await T3Client.fetchWebSocketTicket(baseURL: url, accessToken: token,
            session: http, timeoutInterval: attempt == 1 ? 10 : 15)
        try Task.checkCancellation()
        guard !ticket.isEmpty else { throw T3CodeError.invalidResponse }
        T3Client.logTiming("线路取票", since: start)
        let candidate = T3Client(credentials: T3Credentials(baseURL: url, accessToken: token), session: sockets)
        do {
            try await candidate.connect(skipDescriptorCheck: true, preFetchedTicket: ticket)
            // Search config and focused thread concurrently with initial shell sync.
            let resume = recent.flatMap { $0.expiresAt > .now ? $0.replay : nil }
            let shell = await candidate.subscription("orchestration.subscribeShell",
                                                     payload: resume?.request ?? T3ShellWire.completionRequest)
            let config = await candidate.subscribe("subscribeServerConfig", payload: .object([
                "omitKeybindings": .bool(true), "usageLimitSources": .bool(true),
                "providerStatusDeltas": .bool(true), "modelCapabilityProfiles": .bool(true)
            ]))
            var thread: (String, T3Client.Subscription)?
            if let focused { thread = (focused, await subscribeThread(focused, on: candidate)) }
            let prepared = try await prepareInitialShell(on: candidate, subscription: shell,
                                                         resume: resume, attempt: attempt)
            try Task.checkCancellation()
            return ReadyRoute(url: url, client: candidate, shell: prepared.feed, snapshot: prepared.snapshot,
                              resumedShell: prepared.resumed, config: config, thread: thread)
        } catch {
            await candidate.disconnect()
            throw error
        }
    }

    private static func prepareInitialShell(
        on candidate: T3Client, subscription: T3Client.Subscription, resume: T3ShellReplay?, attempt: Int
    ) async throws -> (feed: Feed, snapshot: CodeJSONValue, resumed: Bool) {
        if let resume {
            let result = try? await withThrowingTaskGroup(of: T3ShellReplay.Step.self) { group in
                group.addTask {
                    var replay = resume
                    for try await value in subscription.stream {
                        let step = replay.consume(value)
                        if step != .waiting { return step }
                    }
                    return .fullRequired
                }
                group.addTask {
                    try await Task.sleep(for: .milliseconds(1_200))
                    return .fullRequired
                }
                defer { group.cancelAll() }
                return try await group.next() ?? .fullRequired
            }
            try Task.checkCancellation()
            if case .resumed(let snapshot) = result {
                return (subscription.stream, snapshot, true)
            }
            if case .fresh(let snapshot) = result {
                return (subscription.stream, snapshot, false)
            }

            // Old/restarted peers, unavailable replay, malformed data and timeouts
            // fall back on the same socket, without trusting any replayed row.
            await candidate.cancelSubscription(subscription)
            let cold = await candidate.subscription("orchestration.subscribeShell", payload: T3ShellWire.sparseRequest)
            return (cold.stream, try await awaitFullShell(cold.stream, attempt: attempt), false)
        }
        do {
            return (subscription.stream, try await awaitFullShell(subscription.stream, attempt: attempt), false)
        } catch T3ClientError.serverFailure {
            // Some protocol-v2 peers strictly reject the optional marker argument.
            // Repeat the read with the previous payload; permissions still come from T3.
            try Task.checkCancellation()
            await candidate.cancelSubscription(subscription)
            let compatible = await candidate.subscription("orchestration.subscribeShell", payload: T3ShellWire.sparseRequest)
            return (compatible.stream, try await awaitFullShell(compatible.stream, attempt: attempt), false)
        }
    }

    private static func awaitFullShell(_ shell: Feed, attempt: Int) async throws -> CodeJSONValue {
        try await withThrowingTaskGroup(of: CodeJSONValue.self) { group in
            group.addTask {
                for try await value in shell {
                    guard value.t3String("kind") == "snapshot", value.field("resolvedRepositoryIdentityRoots") == nil
                    else { continue }
                    guard T3ShellWire.isFullSnapshot(value) else { throw T3CodeError.invalidResponse }
                    return value
                }
                throw T3CodeError.disconnected
            }
            group.addTask {
                // 对齐 T3 setup/open timeout（15s），避免 5G/隧道首次拉取完整 shell 快照超时误断。
                try await Task.sleep(for: .seconds(15))
                throw T3CodeError.timeout
            }
            defer { group.cancelAll() }
            guard let value = try await group.next() else { throw T3CodeError.disconnected }
            return value
        }
    }

    private struct RouteResult: Sendable {
        let address: String
        let elapsed: Double
        let result: Result<ReadyRoute, Error>
    }

    #if DEBUG && TOKENBOARD_SNAPSHOT_CHECKS
    // Only the standalone socket fixture may control the measured sample and
    // hold a hedge until its sibling wins. The app always uses real timings.
    private var fixtureRouteRace: (latency: Double, holdHedge: (@Sendable (String) async throws -> Void)?)?

    func configureRouteRaceFixture(
        measuredLatency: Double, holdHedge: (@Sendable (String) async throws -> Void)? = nil
    ) {
        fixtureRouteRace = (measuredLatency, holdHedge)
    }
    #endif

    private func raceRoutes(
        _ candidates: [String], token: String, host: String, credential: Data, attempt: Int
    ) async throws -> ReadyRoute {
        let network = (lastPathSignature ?? "initial") + "|"
        let last = T3Settings.lastGoodURL
        func score(_ address: String) -> Double {
            routeHistory[network + address]?.score ?? (T3Settings.sameRoute(last, address) ? 0.35 : 0.5)
        }
        let ordered = candidates.sorted { score($0) < score($1) }
        let http = session, sockets = wsSession, focused = focusedThread
        let reusable = recentShell.flatMap { $0.expiresAt > .now ? $0 : nil }
        let delay = ordered.first.flatMap { routeHistory[network + $0] }
            .map { min(0.15, max(0.025, $0.latency * 1.2)) } ?? 0.015
        #if DEBUG && TOKENBOARD_SNAPSHOT_CHECKS
        let fixtureRouteRace = self.fixtureRouteRace
        #endif
        var winner: ReadyRoute?
        var failures: [Error] = []
        await withTaskGroup(of: RouteResult.self) { group in
            for (index, address) in ordered.enumerated() {
                group.addTask {
                    var start = ContinuousClock.now
                    do {
                        if index > 0 {
                            #if DEBUG && TOKENBOARD_SNAPSHOT_CHECKS
                            if let holdHedge = fixtureRouteRace?.holdHedge {
                                try await holdHedge(address)
                            } else {
                                try await Task.sleep(for: .seconds(min(0.45, delay * Double(index))))
                            }
                            #else
                            try await Task.sleep(for: .seconds(min(0.45, delay * Double(index))))
                            #endif
                        }
                        try Task.checkCancellation()
                        guard let url = URL(string: address) else { throw T3ClientError.invalidURL }
                        start = .now
                        let origin = T3ShellResumeOrigin(host: host, route: url, credential: credential)
                        let recent = reusable.flatMap { $0.origin == origin ? $0 : nil }
                        let ready = try await Self.prepareRoute(url, token: token, http: http, sockets: sockets,
                                                               focused: focused, attempt: attempt, recent: recent)
                        let parts = start.duration(to: .now).components
                        let elapsed = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
                        return RouteResult(address: address, elapsed: elapsed, result: .success(ready))
                    } catch {
                        return RouteResult(address: address, elapsed: 0, result: .failure(error))
                    }
                }
            }
            for await item in group {
                if winner != nil || Task.isCancelled {
                    if case .success(let extra) = item.result { await extra.client.disconnect() }
                    continue
                }
                let key = (lastPathSignature.map { $0 + "|" } ?? network) + item.address
                var history = routeHistory[key] ?? RouteHistory()
                switch item.result {
                case .success(let ready):
                    winner = ready
                    group.cancelAll()
                    #if DEBUG && TOKENBOARD_SNAPSHOT_CHECKS
                    let sample = fixtureRouteRace?.latency ?? item.elapsed
                    #else
                    let sample = item.elapsed
                    #endif
                    history.latency = routeHistory[key] == nil ? sample : history.latency * 0.6 + sample * 0.4
                    history.reliability = 0.7 * history.reliability + 0.3
                case .failure(let error):
                    let failure = mapped(error)
                    failures.append(failure)
                    routeFailures[item.address] = failure.localizedDescription
                    history.reliability *= 0.7
                }
                routeHistory[key] = history
            }
        }
        if let winner {
            guard !Task.isCancelled else {
                await winner.client.disconnect()
                throw CancellationError()
            }
            return winner
        }
        try Task.checkCancellation()
        throw failures.first(where: isRetryableError) ?? failures.first ?? T3CodeError.timeout
    }

    private func resumeConfigWaiters() {
        let waiters = configWaiters
        configWaiters.removeAll()
        for waiter in waiters.values { waiter.resume() }
    }

    private func resumeThreadWaiters(for threadId: String) {
        guard let waiters = threadWaiters.removeValue(forKey: threadId) else { return }
        for waiter in waiters { waiter.resume() }
    }

    private func failThreadWaiters(for threadId: String, with error: Error) {
        guard let waiters = threadWaiters.removeValue(forKey: threadId) else { return }
        for waiter in waiters { waiter.resume(throwing: error) }
    }

    private func failWaiters(with error: Error) {
        let cWaiters = configWaiters
        let tWaiters = threadWaiters
        configWaiters.removeAll()
        threadWaiters.removeAll()
        for waiter in cWaiters.values { waiter.resume(throwing: error) }
        for waiters in tWaiters.values {
            for waiter in waiters { waiter.resume(throwing: error) }
        }
    }

    // 所有配置消费者共享首份列表之后的 300 毫秒，避免每次读取都重新等待。
    private func waitForInitialConfig() async {
        guard config == nil, client != nil, hasShellSnapshot, .now < configDeadline else { return }
        try? await waitForConfig(until: configDeadline)
    }

    private func waitForConfig(until deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        if config != nil { return }
        if client == nil { throw T3CodeError.disconnected }
        let id = UUID()
        let timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            await self?.finishConfigWaiter(id, error: T3CodeError.timeout)
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    cont.resume(throwing: CancellationError())
                } else if config != nil {
                    cont.resume()
                } else if client == nil {
                    cont.resume(throwing: T3CodeError.disconnected)
                } else {
                    configWaiters[id] = cont
                }
            }
        } onCancel: {
            Task { await self.finishConfigWaiter(id, error: CancellationError()) }
        }
    }

    private func finishConfigWaiter(_ id: UUID, error: Error) {
        configWaiters.removeValue(forKey: id)?.resume(throwing: error)
    }

    private func requireCurrentModelConfiguration() async throws {
        try await waitForConfig(until: .now + .seconds(4))
        guard config?.field("providers")?.arrayValue != nil, activeHostKey == pairedHostKey else {
            throw T3CodeError.disconnected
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

    private func restartConnection() {
        teardown()
        recycleURLSession()
        routeFailures.removeAll()
        lastConnectError = nil
        setPhase(!isNetworkSatisfied ? .noNetwork : (isInBackground ? .offline : .connecting))
    }

    // 在同一次 actor 调用内撤销所有权，关闭旧套接字时不阻塞下一轮。
    private func teardown() {
        generation &+= 1
        retryTimer?.cancel()
        retryTimer = nil
        connecting?.cancel()
        connecting = nil
        consecutiveFailures = 0
        clearTransport()
    }

    private func rememberRecentShell() {
        guard hasShellSnapshot, shellResumeSupported, shellBaselineIsAuthoritative, !shellCursor.awaitingSnapshot,
              let sequence = shellCursor.sequence,
              let host = activeHostKey, host == pairedHostKey, !T3Settings.environmentId.isEmpty,
              let route = activeBaseURL, let credential = activeShellCredential,
              let replay = T3ShellReplay(rows: rows, archived: archivedRows, projects: projectsById, sequence: sequence)
        else { return }
        forgetRecentShell()
        let id = UUID()
        let expires = ContinuousClock.now + .seconds(60)
        recentShell = RecentShell(id: id, origin: T3ShellResumeOrigin(host: host, route: route, credential: credential),
                                  expiresAt: expires, replay: replay)
        recentShellExpiry = Task { [weak self] in
            do { try await Task.sleep(until: expires, clock: .continuous) } catch { return }
            await self?.expireRecentShell(id)
        }
    }

    private func expireRecentShell(_ id: UUID) {
        guard recentShell?.id == id else { return }
        forgetRecentShell()
    }

    private func forgetRecentShell() {
        recentShell = nil
        recentShellExpiry?.cancel()
        recentShellExpiry = nil
    }

    private func clearTransport(keepRecentShell: Bool = false) {
        if !keepRecentShell { forgetRecentShell() }
        let current = client
        client = nil
        activeBaseURL = nil
        activeHostKey = nil
        shellTask?.cancel()
        shellRepairTask?.cancel()
        shellRepairTask = nil
        configTask?.cancel()
        shellTask = nil
        shellSubscription = UUID()
        shellCursor = T3ShellCursor()
        shellResumeSupported = false
        shellBaselineIsAuthoritative = false
        activeShellCredential = nil
        configTask = nil
        rows.removeAll()
        archivedRows.removeAll()
        projectsById.removeAll()
        hasShellSnapshot = false
        config = nil
        shellPresentationCache.reset()
        failWaiters(with: T3CodeError.disconnected)
        for download in historyDownloads.values { download.task.cancel() }
        historyDownloads.removeAll()
        queueOperations.removeAll()
        queueReceipts.removeAll()
        for (_, state) in threadStreams {
            state.task?.cancel()
            for consumer in state.consumers.values { consumer.finish(throwing: T3CodeError.disconnected) }
        }
        threadStreams.removeAll()
        if let current { Task { await current.disconnect() } }
    }

    private func mapped(_ error: Error) -> Error {
        guard let error = error as? T3ClientError else { return error }
        switch error {
        case .httpStatus(let code, let detail): return T3CodeError.httpStatus(code, detail)
        case .notConnected, .connectionClosed, .invalidFrame: return T3CodeError.disconnected
        default: return error
        }
    }

    private func call(
        _ method: String,
        payload: CodeJSONValue = .object([:]),
        timeoutSeconds: TimeInterval = 25
    ) async throws -> CodeJSONValue {
        guard let client, activeHostKey == pairedHostKey else { throw T3CodeError.disconnected }
        callsInFlight += 1
        defer { callsInFlight -= 1 }
        do {
            let response = try await client.call(method, payload: payload, timeoutSeconds: timeoutSeconds)
            guard client === self.client, activeHostKey == pairedHostKey else { throw T3CodeError.disconnected }
            return response
        }
        catch { throw mapped(error) }
    }

    private func json(_ value: some Encodable) -> CodeJSONValue {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(CodeJSONValue.self, from: data) else { return .null }
        return decoded
    }

    // MARK: - Shell / Config 订阅

    private func startShellSubscription(on targetClient: T3Client? = nil, existing: Feed? = nil) {
        guard let activeClient = targetClient ?? client else { return }
        shellTask?.cancel()
        let subscription = UUID()
        shellSubscription = subscription
        shellTask = Task { [weak self] in
            guard let self else { return }
            let stream: Feed
            if let existing { stream = existing }
            else {
                stream = await activeClient.subscribe("orchestration.subscribeShell", payload: T3ShellWire.sparseRequest)
            }
            do {
                for try await value in stream {
                    guard !Task.isCancelled else { return }
                    await self.handleShellValue(value, from: activeClient, subscription: subscription)
                }
                if !Task.isCancelled {
                    await self.handleUnexpectedDrop(for: activeClient)
                }
            } catch {
                if !Task.isCancelled {
                    await self.handleUnexpectedDrop(for: activeClient)
                }
            }
        }
    }

    private func startConfigSubscription(on activeClient: T3Client, stream: Feed) {
        configTask?.cancel()
        configTask = Task { [weak self] in
            guard let self else { return }
            do {
                for try await value in stream {
                    guard !Task.isCancelled else { return }
                    await self.handleConfigValue(value, from: activeClient)
                }
                if !Task.isCancelled {
                    await self.handleUnexpectedDrop(for: activeClient)
                }
            } catch {
                if !Task.isCancelled {
                    await self.handleUnexpectedDrop(for: activeClient)
                }
            }
        }
    }

    private func handleShellValue(_ value: CodeJSONValue, from source: T3Client, subscription: UUID? = nil) {
        guard client === source, subscription == nil || shellSubscription == subscription else { return }
        let kind = value.t3String("kind")
        if kind == "snapshot" {
            // Repository-identity enrichment is not a replacement for the shell rows.
            guard value.field("resolvedRepositoryIdentityRoots") == nil else { return }
            let snapshot = value.field("snapshot") ?? value
            guard snapshot.field("threads")?.arrayValue != nil || snapshot.field("projects")?.arrayValue != nil else {
                recoverShellSnapshot()
                return
            }
            shellRepairTask?.cancel()
            shellRepairTask = nil
            shellCursor.install(snapshot.t3Int("snapshotSequence") ?? value.t3Int("snapshotSequence"))
            shellBaselineIsAuthoritative = shellCursor.sequence != nil
            // A genuine replacement has no obligation to match the previous rows.
            // Start it without a retained previous projection; sparse revisions still reuse rows.
            shellPresentationCache.reset()
            rows.removeAll()
            archivedRows.removeAll()
            projectsById.removeAll()
            if !hasShellSnapshot { configDeadline = .now + .milliseconds(300) }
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
            return
        }
        guard hasShellSnapshot else { return }
        if kind == "snapshot-required" {
            recoverShellSnapshot()
            return
        }
        let sequence = kind == "synchronized" ? value.t3Int("throughSequence") : value.t3Int("sequence")
        if kind == "synchronized", !shellCursor.awaitingSnapshot,
           let confirmedBase = shellCursor.sequence,
           value.objectValue?["throughSequence"] == nil || sequence.map({ $0 >= confirmedBase }) == true {
            shellResumeSupported = true
        }
        guard shellCursor.accepts(sequence) else { return }

        switch kind {
        case "cursor", "synchronized":
            shellCursor.accept(sequence)
        case "thread.updated":
            guard let row = value.field("thread"), let id = row.t3String("id") else {
                shellBaselineIsAuthoritative = false
                return
            }
            if sequence == nil { shellBaselineIsAuthoritative = false }
            shellCursor.accept(sequence)
            putShellRow(row, id: id, archived: value.t3String("location") == "archive")
        case "thread.patched":
            guard let id = value.t3String("threadId"), let patch = value.field("patch") else {
                shellBaselineIsAuthoritative = false
                return
            }
            if sequence == nil { shellBaselineIsAuthoritative = false }
            let archived = value.t3String("location") == "archive"
            if archived, threadRow(id) == nil {
                // The archive has its own query; a missing old archive row is not a broken active shell.
                shellCursor.accept(sequence)
                return
            }
            let base = archived ? threadRow(id) : rows[id]
            guard let base, let row = T3ShellWire.applyPatch(patch, base: base, id: id) else {
                recoverShellSnapshot()
                return
            }
            shellCursor.accept(sequence)
            putShellRow(row, id: id, archived: archived)
        case "thread.removed":
            guard let id = value.t3String("threadId") else {
                shellBaselineIsAuthoritative = false
                return
            }
            if sequence == nil { shellBaselineIsAuthoritative = false }
            shellCursor.accept(sequence)
            guard rows[id] != nil || archivedRows[id] != nil else { return }
            if rows[id] != nil { rows.removeValue(forKey: id) }
            if archivedRows[id] != nil { archivedRows.removeValue(forKey: id) }
            notifyShellObservers()
        case "project.updated":
            guard let project = value.field("project"), let id = project.t3String("id") else {
                shellBaselineIsAuthoritative = false
                return
            }
            if sequence == nil { shellBaselineIsAuthoritative = false }
            shellCursor.accept(sequence)
            guard projectsById[id] != project else { return }
            projectsById[id] = project
            notifyShellObservers()
        case "project.removed":
            guard let id = value.t3String("projectId") else {
                shellBaselineIsAuthoritative = false
                return
            }
            if sequence == nil { shellBaselineIsAuthoritative = false }
            shellCursor.accept(sequence)
            guard projectsById[id] != nil else { return }
            projectsById.removeValue(forKey: id)
            notifyShellObservers()
        default:
            shellBaselineIsAuthoritative = false
        }
    }

    private func recoverShellSnapshot() {
        guard !shellCursor.awaitingSnapshot, let source = client else { return }
        shellCursor.requireSnapshot()
        startShellSubscription()
        let repair = shellSubscription
        shellRepairTask?.cancel()
        shellRepairTask = Task { [weak self, weak source] in
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            guard let source else { return }
            await self?.finishShellRepair(repair, source: source)
        }
    }

    private func finishShellRepair(_ repair: UUID, source: T3Client) {
        guard shellSubscription == repair, shellCursor.awaitingSnapshot, source === client else { return }
        handleUnexpectedDrop(for: source)
    }

    private func putShellRow(_ row: CodeJSONValue, id: String, archived: Bool) {
        if archived {
            guard rows[id] != nil || archivedRows[id] != row else { return }
            if rows[id] != nil { rows.removeValue(forKey: id) }
            archivedRows[id] = row
        } else {
            guard archivedRows[id] != nil || rows[id] != row else { return }
            if archivedRows[id] != nil { archivedRows.removeValue(forKey: id) }
            rows[id] = row
        }
        emitRowUpdate(row)
        notifyShellObservers()
    }

    private func handleConfigValue(_ value: CodeJSONValue, from source: T3Client) {
        guard client === source else { return }
        if let incoming = value.field("config") {
            config = T3Mapping.configuration(incoming)
            resumeConfigWaiters()
            persistRoutes()
            notifyShellObservers()
            notifyUsageAccountsObservers()
            return
        }
        guard let payload = value.field("payload") else { return }
        let eventType = value.t3String("type")
        if eventType == "usageLimitSourcesUpdated",
           let sources = payload.field("sources")?.arrayValue, var fields = config?.objectValue {
            fields["usageLimitSources"] = .array(sources)
            config = .object(fields)
            notifyUsageAccountsObservers()
            return
        }
        if eventType == "settingsPatched", var fields = config?.objectValue {
            // 对齐 T3 PVe / EPe：{ set: {...}, reset?: [...] }
            var currentSettings = config.flatMap(T3Mapping.settings)?.objectValue ?? [:]
            if let setMap = payload.field("set")?.objectValue {
                for (key, val) in setMap { currentSettings[key] = val }
            }
            for key in payload.t3Array("reset").compactMap(\.stringValue) {
                currentSettings.removeValue(forKey: key)
            }
            fields["settings"] = .object(currentSettings)
            config = .object(fields)
            notifyShellObservers()
            notifyUsageAccountsObservers()
            return
        }
        if eventType == "discoveryUpdated", var fields = config?.objectValue {
            // 对齐 T3 VVe / BVe：局域网或 Tailscale 端点变更时实时持久化线路
            if let endpoints = payload.field("directEndpoints")?.arrayValue {
                fields["directEndpoints"] = .array(endpoints)
                config = .object(fields)
                persistRoutes()
            }
            return
        }
        // 时间戳补丁只有本轮检查过的实例，不能作为完整列表。
        if eventType == "checkStampsUpdated" { return }
        guard config != nil, payload.field("settings") != nil || payload.field("sparseSettings") != nil
                || payload.field("providers") != nil else { return }
        config = T3Mapping.configuration(payload, previous: config, delta: eventType == "providerStatusDeltas")
        notifyShellObservers()
        notifyUsageAccountsObservers()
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

    func focusThread(_ id: String?) {
        let previous = focusedThread
        focusedThread = id
        guard let previous, previous != id, let state = threadStreams[previous],
              state.consumers.isEmpty, threadWaiters[previous] == nil else { return }
        state.task?.cancel()
        threadStreamEnded(previous, subscription: state.subscription)
    }

    private func ensureThread(_ threadId: String) async throws {
        let source = client
        let start = ContinuousClock.now
        do {
            try await waitForThread(threadId, timeout: focusedThread == threadId ? 8 : 25)
        } catch T3CodeError.timeout {
            // 列表仍然健康时只恢复当前会话，不让单个停滞的订阅拖垮其他页面。
            guard !Task.isCancelled, !isInBackground, focusedThread == threadId,
                  let source, source === client else { throw T3CodeError.timeout }
            try await waitForThread(threadId, timeout: 12)
        }
        T3Client.logTiming("会话可用", since: start)
    }

    private func waitForThread(_ threadId: String, timeout: Double) async throws {
        if let state = threadStreams[threadId], state.hasSnapshot { return }
        if threadStreams[threadId] == nil {
            guard client != nil else { throw T3CodeError.disconnected }
            threadStreams[threadId] = ThreadStream()
            startThreadSubscription(threadId)
        }
        guard let state = threadStreams[threadId], state.task != nil else {
            if threadStreams[threadId]?.hasSnapshot != true { threadStreams.removeValue(forKey: threadId) }
            throw T3CodeError.disconnected
        }
        let subscription = state.subscription
        let timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.timeoutThreadWaiters(for: threadId, subscription: subscription)
        }
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            if let state = threadStreams[threadId], state.hasSnapshot {
                cont.resume()
            } else if client == nil || threadStreams[threadId] == nil {
                cont.resume(throwing: T3CodeError.disconnected)
            } else {
                threadWaiters[threadId, default: []].append(cont)
            }
        }
    }

    private func timeoutThreadWaiters(for threadId: String, subscription: UUID) {
        guard !Task.isCancelled, let state = threadStreams[threadId],
              state.subscription == subscription, !state.hasSnapshot else { return }
        state.task?.cancel()
        failThreadWaiters(for: threadId, with: T3CodeError.timeout)
        threadStreamEnded(threadId, subscription: subscription)
    }

    private static func subscribeThread(
        _ id: String, on client: T3Client, acceptsTextDeltas: Bool = true
    ) async -> T3Client.Subscription {
        await client.subscription("orchestration.subscribeThread", payload: .object([
            "threadId": .string(id), "acceptBoundedSnapshot": .bool(true), "acceptTextDeltas": .bool(acceptsTextDeltas)
        ]))
    }

    private func startThreadSubscription(_ threadId: String, existing: Feed? = nil) {
        guard let client else { return }
        if let previous = threadStreams[threadId]?.subscription { cancelHistoryDownloads(subscription: previous) }
        queueReceipts[threadId] = nil
        let subscription = UUID()
        let acceptsTextDeltas = threadStreams[threadId]?.acceptsTextDeltas ?? true
        let task = Task { [weak self] in
            guard let self else { return }
            let stream: Feed
            if let existing { stream = existing }
            else { stream = await Self.subscribeThread(threadId, on: client, acceptsTextDeltas: acceptsTextDeltas).stream }
            do {
                for try await value in stream { await self.handleThreadValue(threadId: threadId, subscription: subscription, value: value) }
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
        queueOperations[threadId] = nil
        queueReceipts[threadId] = nil
        cancelHistoryDownloads(subscription: subscription)
        failThreadWaiters(for: threadId, with: T3CodeError.disconnected)
        for consumer in state.consumers.values { consumer.finish(throwing: T3CodeError.disconnected) }
    }

    private func insert(_ item: CodeJSONValue, into state: inout ThreadStream) {
        guard let id = item.t3String("id") else { return }
        let old = state.items[id]
        if old?.t3String("type") == "user_message",
           let previousMessage = old?.t3String("messageId"),
           previousMessage != item.t3String("messageId") || item.t3String("type") != "user_message",
           state.userItemByMessageID[previousMessage] == id {
            state.userItemByMessageID[previousMessage] = nil
        }
        T3TurnItemOrder.upsert(item, items: &state.items, order: &state.order)
        state.runtimeItems.replace(id: id, previous: old, current: item)
        state.asyncAnswers.replace(itemID: id, previous: old, current: item)
        indexUserItem(item, state: &state)
    }

    private func indexUserItem(_ item: CodeJSONValue?, state: inout ThreadStream) {
        guard let item, item.t3String("type") == "user_message",
              let message = item.t3String("messageId"), let id = item.t3String("id") else { return }
        state.userItemByMessageID[message] = id
    }

    private func hidesQueuedInput(_ raw: CodeJSONValue, state: ThreadStream, isTurnItem: Bool) -> Bool {
        T3QueueChange.hidesQueuedInput(raw, run: raw.t3String("runId").flatMap { state.runs[$0] }, isTurnItem: isTurnItem)
    }

    private func handleThreadValue(threadId: String, subscription: UUID, value: CodeJSONValue) {
        guard threadStreams[threadId]?.subscription == subscription,
              var state = threadStreams.removeValue(forKey: threadId) else { return }
        let kind = value.t3String("kind")
        if kind != "snapshot", state.hasSnapshot,
           let sequence = value.t3Int("sequence"), sequence <= state.serverSequence {
            threadStreams[threadId] = state
            return
        }
        var pending: [(String, [String: CodeJSONValue])] = []
        var needsTimelineSync = false
        var queueMayHaveChanged = false
        var projectedItem: CodeTimelineItem?

        switch kind {
        case "snapshot":
            cancelHistoryDownloads(subscription: subscription)
            let snapshotWrapper = value.field("snapshot")
            let projection = value.field("projection")
                ?? snapshotWrapper?.field("projection")
                ?? value
            state.projection = projection
            state.hasSnapshot = true
            state.snapshotRevision = UUID()
            state.serverSequence = value.t3Int("snapshotSequence") ?? snapshotWrapper?.t3Int("snapshotSequence") ?? 0
            let cursor = value.t3String("historyCursor") ?? snapshotWrapper?.t3String("historyCursor")
            let hasMore = value.t3Bool("hasMoreHistory")
                ?? snapshotWrapper?.t3Bool("hasMoreHistory")
                ?? (cursor != nil)
            state.historyCursor = cursor
            state.hasMoreHistory = hasMore
            T3TurnItemOrder.snapshot(
                projection.t3Array("turnItems") + projection.t3Array("visibleTurnItems").compactMap { $0.field("item") },
                items: &state.items, order: &state.order
            )
            state.userItemByMessageID.removeAll(keepingCapacity: true)
            state.runtimeItems.reset()
            state.asyncAnswers = T3AsyncAnswerIndex()
            for id in state.order {
                let item = state.items[id]
                indexUserItem(item, state: &state)
                state.runtimeItems.replace(id: id, previous: nil, current: item)
                state.asyncAnswers.replace(itemID: id, previous: nil, current: item)
            }
            state.messages.removeAll()
            state.plans.removeAll()
            state.runs.removeAll()
            state.runtimeRequests.removeAll()
            for message in projection.t3Array("messages") {
                if let id = message.t3String("id") { state.messages[id] = message }
            }
            for plan in projection.t3Array("plans") {
                if let id = plan.t3String("id") { state.plans[id] = plan }
            }
            for run in projection.t3Array("runs") {
                if let id = run.t3String("id") { state.runs[id] = run }
            }
            for request in projection.t3Array("runtimeRequests") {
                if let id = request.t3String("id") { state.runtimeRequests[id] = request }
            }
            refreshApprovals(&state, threadId: threadId)
            state.status = statusSnapshot(threadId: threadId, state: state)
            needsTimelineSync = true
            queueMayHaveChanged = true

        case "text-delta":
            guard state.hasSnapshot, state.acceptsTextDeltas,
                  let change = T3ThreadDelta.apply(
                      value, messages: &state.messages, items: &state.items, plans: &state.plans
                  ) else {
                let shouldRecover = state.acceptsTextDeltas
                state.acceptsTextDeltas = false
                state.task?.cancel()
                state.hasSnapshot = false
                threadStreams[threadId] = state
                if shouldRecover {
                    // A single thread can repair its baseline without restarting the list/socket.
                    // Renegotiate full updates to avoid a loop with a mismatching server.
                    startThreadSubscription(threadId)
                } else {
                    threadStreamEnded(threadId, subscription: subscription)
                }
                return
            }
            state.serverSequence = max(state.serverSequence, value.t3Int("sequence") ?? 0)
            if let item = change.item, let id = item.t3String("id"), let kind = item.t3String("type") {
                if !change.done, !change.chunk.isEmpty, kind == "assistant_message" || kind == "reasoning" {
                    pending.append((kind == "reasoning" ? "thinking_delta" : "text_delta", [
                        "messageId": .string(id), "delta": .string(change.chunk), "timestamp": .string(change.occurredAt)
                    ]))
                } else if let entry = timelineEntry(item, threadId: threadId, state: state) {
                    projectedItem = entry.item
                    projectedItem?.ordinal = entry.ordinal
                    pending.append(("timeline_item", [:]))
                }
            }
            if change.done {
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            }
            threadStreams[threadId] = state
            for (type, data) in pending {
                emit(threadId: threadId, type: type, data: data, item: type == "timeline_item" ? projectedItem : nil)
            }
            return

        case "event":
            state.serverSequence = max(state.serverSequence, value.t3Int("sequence") ?? 0)
            let event = value.field("event")
            let payload = event?.field("payload")
            switch event?.t3String("type") {
            case "turn-item.updated":
                guard let payload else { break }
                let previousItem = payload.t3String("id").flatMap { state.items[$0] }
                var affectedAnswers: Set<String> = []
                if let id = T3AsyncAnswerIndex.questionAnswerMessageID(previousItem) { affectedAnswers.insert(id) }
                if let id = T3AsyncAnswerIndex.questionAnswerMessageID(payload) { affectedAnswers.insert(id) }
                let observedAnswers = knownAsyncAnswers(affectedAnswers, in: state)
                let previousBindings = asyncAnswerBindings(observedAnswers, in: state)
                let wasFolded = isFoldedAsyncAnswer(
                    T3AsyncAnswerIndex.userTurnMessageID(previousItem), runID: previousItem?.t3String("runId"), in: state
                )
                insert(payload, into: &state)
                if !observedAnswers.isEmpty, previousBindings != asyncAnswerBindings(observedAnswers, in: state) {
                    // The card can resolve after its duplicate bubble was sent,
                    // or a fresher result can move the answer to another run.
                    needsTimelineSync = true
                }
                if hidesQueuedInput(payload, state: state, isTurnItem: true) { break }
                if isFoldedAsyncAnswer(
                    T3AsyncAnswerIndex.userTurnMessageID(payload), runID: payload.t3String("runId"), in: state
                ) {
                    if previousItem != nil && !wasFolded { needsTimelineSync = true }
                    break
                }
                if !needsTimelineSync, let previousItem,
                   let id = payload.t3String("id"),
                   let itemType = payload.t3String("type"),
                   (itemType == "assistant_message" || itemType == "reasoning"),
                   let delta = T3ThreadDelta.legacyItemSuffix(from: previousItem, to: payload) {
                    pending.append((
                        itemType == "reasoning" ? "thinking_delta" : "text_delta",
                        ["messageId": .string(id), "delta": .string(delta)]
                    ))
                } else if !needsTimelineSync, let entry = timelineEntry(payload, threadId: threadId, state: state) {
                    projectedItem = entry.item
                    projectedItem?.ordinal = entry.ordinal
                    pending.append(("timeline_item", [:]))
                }
                if payload.t3String("requestId") != nil || previousItem?.t3String("requestId") != nil {
                    let before = state.approvals
                    refreshApprovals(&state, threadId: threadId)
                    for (requestId, context) in state.approvals where before[requestId]?.request != context.request {
                        pending.append(("approval_request", ["request": json(context.request)]))
                    }
                    for requestId in before.keys where state.approvals[requestId] == nil {
                        pending.append(("approval_resolved", ["requestId": .string(requestId)]))
                    }
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "turn-item.text-delta", "turn-item.reasoning-delta":
                guard let payload,
                      let id = payload.t3String("itemId") ?? payload.t3String("id"),
                      let delta = payload.t3String("delta") ?? payload.t3String("text"),
                      !delta.isEmpty else { break }
                let isReasoning = event?.t3String("type") == "turn-item.reasoning-delta"
                if var existing = state.items[id]?.objectValue {
                    existing["text"] = .string((existing["text"]?.stringValue ?? "") + delta)
                    state.items[id] = .object(existing)
                }
                pending.append((
                    isReasoning ? "thinking_delta" : "text_delta",
                    ["messageId": .string(id), "delta": .string(delta)]
                ))
            case "message.updated":
                guard let payload, let id = payload.t3String("id") else { break }
                state.messages[id] = payload
                queueMayHaveChanged = state.queuedMessageIDs.contains(id)
                // 同一条用户消息同时有 message 与 turn item 两套事件，item 才是对话流的权威来源
                // （t3code packages/client-runtime/src/work-log/threadFeed.ts 只用 item），
                // 已经有对应 item 时不再单独发气泡，否则会变成两个气泡。
                let hasItem = state.userItemByMessageID[id] != nil
                if payload.t3String("role") == "user", !hasItem,
                   !state.queuedMessageIDs.contains(id), !hidesQueuedInput(payload, state: state, isTurnItem: false),
                   !isFoldedAsyncAnswer(T3AsyncAnswerIndex.asyncMessageID(id), runID: payload.t3String("runId"), in: state),
                   let entry = T3Mapping.messageEntry(payload, engine: engineName(threadId: threadId, state: state)) {
                    projectedItem = entry.item
                    projectedItem?.ordinal = entry.ordinal
                    pending.append(("timeline_item", [:]))
                }
            case "plan.updated":
                if let payload, let id = payload.t3String("id") { state.plans[id] = payload }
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
                   var projection = state.projection?.objectValue {
                    var turns = projection["providerTurns"]?.arrayValue ?? []
                    if let index = turns.firstIndex(where: { $0.t3String("id") == id }) {
                        turns[index] = payload
                    } else {
                        turns.append(payload)
                    }
                    projection["providerTurns"] = .array(turns)
                    state.projection = .object(projection)
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "provider-thread.updated":
                if let payload, let id = payload.t3String("id"),
                   var projection = state.projection?.objectValue {
                    var threads = projection["providerThreads"]?.arrayValue ?? []
                    if let index = threads.firstIndex(where: { $0.t3String("id") == id }) {
                        threads[index] = payload
                    } else {
                        threads.append(payload)
                    }
                    projection["providerThreads"] = .array(threads)
                    state.projection = .object(projection)
                }
                let next = statusSnapshot(threadId: threadId, state: state)
                if next != state.status {
                    state.status = next
                    pending.append(("status_changed", statusPayload(next)))
                }
            case "run.created", "run.updated":
                if let payload, let id = payload.t3String("id") {
                    let wasQueued = state.runs[id]?.t3String("status") == "queued"
                    let queued = payload.t3String("status") == "queued"
                    queueMayHaveChanged = wasQueued || queued
                    state.runs[id] = payload
                    if wasQueued, !queued, payload.t3String("status") != "cancelled",
                       let messageID = payload.t3String("userMessageId"),
                       let itemID = state.userItemByMessageID[messageID], let item = state.items[itemID],
                       !isFoldedAsyncAnswer(T3AsyncAnswerIndex.userTurnMessageID(item), runID: item.t3String("runId"), in: state),
                       let entry = timelineEntry(item, threadId: threadId, state: state) {
                        projectedItem = entry.item
                        pending.append(("timeline_item", [:]))
                    }
                }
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
            case "thread.created", "thread.updated", "thread.metadata-updated", "thread.model-selection-updated",
                 "thread.provider-switched", "thread.runtime-mode-updated", "thread.interaction-mode-updated",
                 "thread.tags-updated", "thread.tool-overrides-updated",
                 "thread.archived", "thread.unarchived", "thread.deleted",
                 "thread.settled", "thread.unsettled", "thread.snoozed", "thread.unsnoozed",
                 "thread.pinned", "thread.unpinned", "thread.auto-settle-set",
                 "thread.pin-reordered", "thread.active-reordered",
                 "thread.visited", "thread.marked-unread",
                 "thread.pull-request-synced", "thread.issue-synced", "thread.guest-share-updated":
                if let payload, var projection = state.projection?.objectValue {
                    projection["thread"] = payload
                    state.projection = .object(projection)
                }
                let next = statusSnapshot(threadId: threadId, state: state, preferThread: true)
                if hasConfigurationChange(next, state.status) {
                    pending.append(("config_changed", configurationPayload(next)))
                }
                state.status = next
            default:
                break
            }

        default:
            break
        }

        if queueMayHaveChanged {
            let queued = state.runs.values.filter { $0.t3String("status") == "queued" }
            state.queuedMessageIDs = Set(queued.compactMap { $0.t3String("userMessageId") })
            let next = T3Mapping.queuedRuns(runs: queued, messages: state.messages)
            if next != state.queuedRuns {
                state.queuedRuns = next
                if !needsTimelineSync { pending.append(("queue_changed", [:])) }
            }
        }

        threadStreams[threadId] = state
        if state.hasSnapshot { resumeThreadWaiters(for: threadId) }
        if needsTimelineSync { emitTimelineSync(threadId: threadId, state: state) }
        for (type, data) in pending {
            emit(threadId: threadId, type: type, data: data,
                 item: type == "timeline_item" ? projectedItem : nil,
                 queue: type == "queue_changed" ? state.queuedRuns : nil)
        }
    }

    private func refreshApprovals(_ state: inout ThreadStream, threadId: String) {
        let pending = state.runtimeRequests.values.compactMap { request -> (String, CodeJSONValue)? in
            guard request.t3String("status") == "pending", let id = request.t3String("id") else { return nil }
            return (id, request)
        }
        let items = state.runtimeItems.items(for: Set(pending.map { $0.0 }), in: state.items)
        var next: [String: T3Mapping.ApprovalContext] = [:]
        for (id, request) in pending {
            if let context = T3Mapping.approval(request: request, item: items[id], threadId: threadId) {
                next[id] = context
            }
        }
        for id in state.approvals.keys where next[id] == nil {
            guard let request = state.runtimeRequests[id], request.t3String("status") != "pending" else { continue }
            runtimeReplies.removeResolved(.init(threadID: threadId, requestID: id))
        }
        state.approvals = next
    }

    private func emit(
        threadId: String, type: String, data: [String: CodeJSONValue],
        item: CodeTimelineItem? = nil, snapshot: CodeLiveTimelineSnapshot? = nil,
        queue: [CodeQueuedRun]? = nil
    ) {
        guard var state = threadStreams[threadId] else { return }
        state.emitSequence += 1
        threadStreams[threadId] = state
        guard !state.consumers.isEmpty else { return }
        let event = CodeSSEEvent(
            seq: state.emitSequence, type: type, sessionId: threadId,
            sourceClient: "t3", timestamp: Date().ISO8601Format(), data: .object(data),
            timelineItem: item, timelineSnapshot: snapshot, queuedRuns: queue
        )
        for consumer in state.consumers.values { consumer.yield(event) }
    }

    private func emitTimelineSync(threadId: String, state: ThreadStream) {
        let snapshot = state.consumers.isEmpty ? nil : timelineSnapshot(threadId: threadId, state: state)
        emit(threadId: threadId, type: "timeline_sync", data: [:], snapshot: snapshot)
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
        if hasConfigurationChange(next, previous) {
            emit(threadId: id, type: "config_changed", data: configurationPayload(next))
        }
    }

    private func hasConfigurationChange(_ new: StatusSnapshot, _ old: StatusSnapshot) -> Bool {
        new.title != old.title || new.model != old.model || new.thinking != old.thinking ||
        new.modelOptions != old.modelOptions ||
        new.instanceID != old.instanceID || new.runtimeMode != old.runtimeMode ||
        new.interactionMode != old.interactionMode
    }

    private func configurationPayload(_ snapshot: StatusSnapshot) -> [String: CodeJSONValue] {
        [
            "title": .string(snapshot.title),
            "model": snapshot.model.map(CodeJSONValue.string) ?? .null,
            "thinkingLevel": snapshot.thinking.map(CodeJSONValue.string) ?? .null,
            "modelOptions": snapshot.modelOptions.map(CodeJSONValue.object) ?? .null,
            "instanceId": snapshot.instanceID.map(CodeJSONValue.string) ?? .null,
            "runtimeMode": snapshot.runtimeMode.map(CodeJSONValue.string) ?? .null,
            "interactionMode": snapshot.interactionMode.map(CodeJSONValue.string) ?? .null,
        ]
    }

    private func statusSnapshot(
        threadId: String,
        state: ThreadStream,
        row explicitRow: CodeJSONValue? = nil,
        preferThread: Bool = false
    ) -> StatusSnapshot {
        let row = explicitRow ?? threadRow(threadId)
        let thread = state.projection?.field("thread")
        let fromThread = preferThread || (thread?.t3String("updatedAt") ?? "") > (row?.t3String("updatedAt") ?? "")
        let header = (fromThread ? thread ?? row : row ?? thread)
        let fallback = fromThread ? row : thread
        let selection: CodeJSONValue? = if header?.objectValue?["modelSelection"] != nil {
            header?.field("modelSelection")
        } else {
            fallback?.field("modelSelection")
        }
        let usage = T3Mapping.contextUsage(projection: state.projection)
        var snapshot = StatusSnapshot()
        snapshot.running = row.map { T3Mapping.isRunning(row: $0) } ?? false
        snapshot.awaiting = row?.field("pendingRuntimeRequest") != nil || !state.approvals.isEmpty
        let rawTitle = header?.t3String("title") ?? fallback?.t3String("title") ?? ""
        snapshot.title = rawTitle == "New thread" ? "新会话" : rawTitle
        snapshot.model = T3Mapping.modelFullId(selection: selection)
        snapshot.instanceID = selection?.t3String("instanceId")
            ?? header?.t3String("providerInstanceId") ?? fallback?.t3String("providerInstanceId")
        snapshot.thinking = T3Mapping.thinkingLevel(
            selection: selection, reasoningOptionId: reasoningOptionId(selection: selection)
        )
        snapshot.modelOptions = T3Mapping.modelOptions(
            selection: selection, reasoningOptionId: reasoningOptionId(selection: selection)
        )
        snapshot.runtimeMode = header?.t3String("runtimeMode") ?? fallback?.t3String("runtimeMode")
        snapshot.interactionMode = header?.t3String("interactionMode") ?? fallback?.t3String("interactionMode")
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

    private func timelineSnapshot(threadId: String, state: ThreadStream) -> CodeLiveTimelineSnapshot {
        CodeLiveTimelineSnapshot(
            timeline: timelineItems(threadId: threadId, state: state),
            approvals: state.approvals.values.map(\.request).sorted { $0.createdAt < $1.createdAt },
            queuedRuns: state.queuedRuns,
            hasMoreHistory: state.hasMoreHistory,
            session: sessionSummary(threadId: threadId, state: state)
        )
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
            engine: engineName(threadId: threadId, state: state),
            plans: state.plans
        )
    }

    private func knownAsyncAnswers(_ keys: Set<String>, in state: ThreadStream) -> Set<String> {
        Set(keys.filter { state.userItemByMessageID[$0] != nil || state.messages[$0] != nil })
    }

    private func asyncAnswerBindings(_ keys: Set<String>, in state: ThreadStream) -> [String: T3AsyncAnswerIndex.Run] {
        state.asyncAnswers.bindings(for: keys, items: state.items, order: state.order)
    }

    private func isFoldedAsyncAnswer(_ messageID: String?, runID: String?, in state: ThreadStream) -> Bool {
        guard let messageID, state.asyncAnswers.hasAssociations,
              let binding = asyncAnswerBindings([messageID], in: state)[messageID] else { return false }
        return binding.id == runID
    }

    private func timelineItems(
        threadId: String, state: ThreadStream, ids: ArraySlice<String>? = nil
    ) -> [CodeTimelineItem] {
        let engine = engineName(threadId: threadId, state: state)
        // T3 renders turn items, not a second overlapping stream of messages.
        // The message projection is only a compatibility fallback.
        guard !state.order.isEmpty else {
            return state.messages.values
                .filter { !hidesQueuedInput($0, state: state, isTurnItem: false) }
                .compactMap { T3Mapping.messageEntry($0, engine: engine)?.item }
                .sorted { $0.timestamp < $1.timestamp }
        }
        let selection = threadRow(threadId)?.field("modelSelection")
            ?? state.projection?.field("thread")?.field("modelSelection")
        let model = T3Mapping.modelFullId(selection: selection)
        let orderedIDs = ids ?? state.order[...]
        // Paging a settled prefix reads only the answer links that occur in
        // that prefix. An ordinary thread without answers needs no extra pass.
        let folded: [String: T3AsyncAnswerIndex.Run] = if state.asyncAnswers.hasAssociations {
            asyncAnswerBindings(Set(orderedIDs.lazy.compactMap {
                T3AsyncAnswerIndex.userTurnMessageID(state.items[$0])
            }), in: state)
        } else { [:] }
        return orderedIDs.compactMap { id in
            guard let item = state.items[id], !hidesQueuedInput(item, state: state, isTurnItem: true) else { return nil }
            if !folded.isEmpty, let msgId = T3AsyncAnswerIndex.userTurnMessageID(item),
               let binding = folded[msgId], binding.id == item.t3String("runId") {
                return nil
            }
            return T3Mapping.timelineEntry(item, model: model, engine: engine, plans: state.plans)?.item
        }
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
        let usage = T3Mapping.contextUsage(projection: state?.projection)
        summary.contextTokens = usage.used
        summary.contextWindow = usage.window
        summary.awaitingApproval = summary.awaitingApproval || !(state?.approvals.isEmpty ?? true)
        let subagents = (Array(rows.values) + Array(archivedRows.values)).filter { candidate in
            let lineage = candidate.t3Object("lineage")
            return lineage["relationshipToParent"]?.stringValue == "subagent"
                && lineage["parentThreadId"]?.stringValue == threadId
        }
        if !subagents.isEmpty {
            summary.subagentCount = subagents.count
            let liveRunning = subagents.filter { T3Mapping.isRunning(row: $0) }.count
            summary.runningSubagentCount = max(summary.runningSubagentCount ?? 0, liveRunning)
        }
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
            models: catalog?.visible(summary.engine) ?? [],
            latestSeq: state.emitSequence,
            git: nil,
            hasMoreHistory: state.hasMoreHistory,
            historyCursor: state.historyCursor,
            queuedRuns: state.queuedRuns
        )
    }

    // MARK: - 模型选择

    private func modelRecord(instanceId: String, slug: String?) -> CodeJSONValue? {
        guard let slug else { return nil }
        return config?.t3Array("providers")
            .first { $0.t3String("instanceId") == instanceId }?
            .t3Array("models")
            .first { model in
                model.t3String("slug") == slug ||
                model.t3Array("aliases").contains(where: { $0.stringValue == slug })
            }
    }

    private func reasoningOptionId(selection: CodeJSONValue?) -> String? {
        guard let selection,
              let instanceId = selection.t3String("instanceId"),
              let slug = selection.t3String("model") else { return nil }
        return modelRecord(instanceId: instanceId, slug: slug)
            .flatMap { T3Mapping.reasoningDescriptor(model: $0) }?
            .t3String("id")
    }

    private func modelSelection(
        engine: String, model: String?, thinkingLevel: String?, existing: CodeJSONValue? = nil,
        projectId: String? = nil, modelIsSlug: Bool = false,
        optionUpdates: [String: CodeJSONValue]? = nil
    ) throws -> (instanceId: String, json: CodeJSONValue) {
        guard let config, let catalog else { throw T3CodeError.modelUnavailable }
        let known = Set(config.t3Array("providers").compactMap { $0.t3String("instanceId") })
        let resolved = T3ModelWire.resolve(engine: engine, model: model, availableInstances: known, modelIsSlug: modelIsSlug)
        let id = resolved.instanceID
        guard let slug = resolved.slug ?? catalog.preferred(id)?.id, !slug.isEmpty,
              known.contains(id) else { throw T3CodeError.modelUnavailable }
        let retained = existing?.t3String("instanceId") == id && existing?.t3String("model") == slug
        if !retained {
            let usable = catalog.readyEngines(T3Mapping.engines(config: config), project: projectId)
            guard usable.contains(where: { $0.engine == id }),
                  catalog.visible(id).contains(where: { $0.matchesModelID(slug) }) else {
                throw T3CodeError.modelUnavailable
            }
        }
        let record = modelRecord(instanceId: id, slug: slug)
        let descriptor = record.flatMap { T3Mapping.reasoningDescriptor(model: $0) }
        let existingOptions = retained ? T3ModelWire.options(in: existing) : []
        guard var options = T3ModelWire.replaceReasoning(
            requested: thinkingLevel, descriptor: descriptor, options: existingOptions
        ) else {
            throw T3CodeError.reasoningUnavailable
        }
        if let optionUpdates, !optionUpdates.isEmpty {
            let allDescriptors = record.map { T3Mapping.descriptors(model: $0) } ?? []
            for (optId, optValue) in optionUpdates.sorted(by: { $0.key < $1.key }) {
                let optDescriptor = allDescriptors.first(where: { $0.t3String("id") == optId })
                if let updated = T3ModelWire.replaceOption(
                    id: optId, value: optValue, descriptor: optDescriptor, options: options
                ) {
                    options = updated
                }
            }
        }
        return (id, .object(["instanceId": .string(id), "model": .string(slug), "options": .array(options)]))
    }

    private func defaultRuntimeMode(provider: String, projectId: String? = nil) -> String {
        let supported = config?.t3Array("providers")
            .first { $0.t3String("instanceId") == provider }?
            .t3Array("supportedRuntimeModes")
            .compactMap(\.stringValue) ?? []
        let projectPreferred = projectId.flatMap { catalog?.projectRuntimeModes[$0] }
        let preferred = projectPreferred ?? config?.field("settings")?.t3String("defaultRuntimeMode") ?? "approval-required"
        if supported.isEmpty || supported.contains(preferred) { return preferred }
        if supported.contains("approval-required") { return "approval-required" }
        return supported[0]
    }

    // MARK: - 读接口

    /// 复用当前已建立的 T3 WebSocket 拉取用量汇总（避免 T3UsageStore 每次重连握手）。
    func fetchUsageSummary(payload: CodeJSONValue) async throws -> CodeJSONValue {
        try await ensureConnected()
        return try await call("server.getUsageSummary", payload: payload)
    }

    /// 读取 T3 服务端配置里自带的各 CLI 额度窗口（`providers[].usageLimits`）；
    /// `forceRefresh == true` 时主动向 T3 触发 `server.refreshProviders({ limitsOnly: true, fresh: true })` 并同步最新 config。
    func fetchProviderUsageAccounts(forceRefresh: Bool = false) async -> [ProviderAccount] {
        if config == nil || forceRefresh {
            try? await ensureConnected()
            await waitForInitialConfig()
        }
        if forceRefresh, let source = client {
            _ = try? await call(
                "server.refreshProviders",
                payload: .object(["limitsOnly": .bool(true), "fresh": .bool(true)])
            )
            if let fresh = try? await call("server.getConfig", payload: .object([:])), client === source {
                let nextConfig = fresh.field("config") ?? fresh
                // getConfig 不含订阅专属的额外额度来源。
                let streamFields: CodeJSONValue = .object(["usageLimitSources": config?.field("usageLimitSources") ?? .array([])])
                config = T3Mapping.configuration(nextConfig, previous: streamFields)
                notifyShellObservers()
                notifyUsageAccountsObservers()
            }
        }
        return T3Mapping.usageLimitAccounts(config: config)
    }

    /// 通过 T3 原生 `filesystem.browse` 浏览 Mac 目录（无需 tbcode）。
    func browseDirectory(path: String) async throws -> MacFileListing {
        try await ensureConnected()
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = trimmed.isEmpty ? (config?.t3String("cwd") ?? "/") : trimmed
        let normalized = target.hasSuffix("/") ? target : target + "/"
        let result = try await call("filesystem.browse", payload: .object(["partialPath": .string(normalized)]))
        let parent = result.t3String("parentPath") ?? target
        let cleanPath = parent.count > 1 && parent.hasSuffix("/") ? String(parent.dropLast()) : parent
        let entries = result.t3Array("entries").compactMap { entry -> MacFileEntry? in
            guard let fullPath = entry.t3String("fullPath"), let name = entry.t3String("name") else { return nil }
            return MacFileEntry(name: name, path: fullPath, isDir: true, size: 0)
        }
        let parentDir = cleanPath == "/" ? nil : URL(fileURLWithPath: cleanPath).deletingLastPathComponent().path
        return MacFileListing(path: cleanPath, parent: parentDir, entries: entries)
    }

    func readWorkspaceFile(
        path: String,
        onProgress: (@Sendable (FileDownloadProgress) -> Void)? = nil
    ) async throws -> T3WorkspaceFile {
        try await ensureConnected()
        guard let source = client, let baseURL = activeBaseURL, let host = activeHostKey else {
            throw T3CodeError.disconnected
        }
        let roots = projectsById.values.compactMap { $0.t3String("workspaceRoot") }
            + rows.values.compactMap { $0.t3String("worktreePath") }
            + archivedRows.values.compactMap { $0.t3String("worktreePath") }
        guard let target = T3WorkspacePath.resolve(path, roots: roots) else {
            // An explicitly requested directory can still use the existing directory picker.
            if path.hasSuffix("/") { return .directory(try await browseDirectory(path: path)) }
            throw T3ClientError.serverFailure("此文件不在已连接的 T3 项目或工作树内。")
        }
        if target.relativePath.isEmpty || path.hasSuffix("/") {
            return .directory(try await listWorkspaceFolder(target))
        }
        do {
            let result = try await call("assets.createUrl", payload: .object(["resource": .object([
                "_tag": .string("draft-workspace-file"),
                "cwd": .string(target.root),
                "path": .string(target.relativePath),
                "disposition": .string("attachment"),
            ])]))
            guard let relative = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
            guard source === client, pairedHostKey == host, !Task.isCancelled else { throw T3CodeError.disconnected }
            var request = URLRequest(url: try resolveRelativeURL(relative, baseURL: baseURL))
            request.setValue("Bearer \(try T3Settings.token())", forHTTPHeaderField: "Authorization")
            let maxSize = 64 * 1024 * 1024
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await StreamingHTTPDownloader.shared.fetch(
                    request: request,
                    maxBytes: maxSize,
                    onProgress: onProgress
                )
            } catch StreamingHTTPDownloadError.sizeLimitExceeded {
                throw T3ClientError.serverFailure("此文件超过 64 MB 预览上限。")
            }
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw T3CodeError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "")
            }
            guard source === client, pairedHostKey == host, !Task.isCancelled else { throw T3CodeError.disconnected }
            return .bytes(path: target.absolutePath, data: data,
                          mime: http.mimeType ?? "application/octet-stream", etag: http.value(forHTTPHeaderField: "ETag"))
        } catch {
            // Protocol-v2 servers without the asset variant can still return UTF-8
            // source text. Never skip the workspace or server permission checks.
            try Task.checkCancellation()
            guard source === client, pairedHostKey == host else { throw T3CodeError.disconnected }
            if let uriError = error as? URLError { throw uriError }
            if let clientError = error as? T3ClientError,
               case .serverFailure(let message) = clientError, message.contains("预览上限") { throw clientError }
            if let codeError = error as? T3CodeError, case .httpStatus(let status, _) = codeError,
               status == 401 || status == 403 { throw codeError }
            let textResult: CodeJSONValue
            do {
                textResult = try await call("projects.readFile", payload: .object([
                    "cwd": .string(target.root), "relativePath": .string(target.relativePath)
                ]))
            } catch let readError {
                if let directory = try? await listWorkspaceFolder(target) { return .directory(directory) }
                throw readError
            }
            guard let contents = textResult.t3String("contents"),
                  textResult.t3Bool("exists") != false else { throw T3CodeError.invalidResponse }
            if textResult.t3Bool("truncated") == true {
                throw T3ClientError.serverFailure("T3 只返回了部分文件，完整预览需要新版 T3 或 tbcode。")
            }
            return .text(path: target.absolutePath, text: contents,
                         byteLength: textResult.t3Int("byteLength") ?? contents.utf8.count)
        }
    }

    private func listWorkspaceFolder(_ target: T3WorkspacePath) async throws -> MacFileListing {
        var input: [String: CodeJSONValue] = ["cwd": .string(target.root)]
        if !target.relativePath.isEmpty { input["directoryPath"] = .string(target.relativePath) }
        let result = try await call("projects.listEntries", payload: .object(input))
        guard let entries = result.field("entries")?.arrayValue else { throw T3CodeError.invalidResponse }
        let children = entries.compactMap { raw -> MacFileEntry? in
            guard let path = raw.t3String("path"), !path.hasPrefix("/"),
                  let location = T3WorkspacePath.resolve(
                    (target.root as NSString).appendingPathComponent(path), roots: [target.root]
                  ), location.absolutePath != target.absolutePath,
                  (location.absolutePath as NSString).deletingLastPathComponent == target.absolutePath else { return nil }
            let name = (location.absolutePath as NSString).lastPathComponent
            return MacFileEntry(name: name, path: location.absolutePath,
                                isDir: raw.t3String("kind") == "directory", size: 0)
        }
        let parent = target.relativePath.isEmpty ? nil : (target.absolutePath as NSString).deletingLastPathComponent
        return MacFileListing(path: target.absolutePath, parent: parent, entries: children)
    }

    func fetchStatus() async throws -> (CodeHostStatus, String) {
        try await ensureConnected()
        return (indexedShell().status, routeLabel)
    }

    func listSessions(engine: String, force: Bool) async throws -> CodeSessionsListResponse {
        if force {
            retryTimer?.cancel()
            retryTimer = nil
        }
        let wasAlreadyConnected = client != nil && hasShellSnapshot && linkPhase.isConnected && activeHostKey == pairedHostKey
        try await ensureConnected()
        if force && wasAlreadyConnected {
            try await forceSyncFromServer()
        }
        let indexed = indexedShell().list
        guard engine != "all" else { return indexed }
        let sessions = indexed.sessions.filter { $0.engine == engine }
        return CodeSessionsListResponse(
            sessions: sessions,
            unavailableEngines: nil,
            projects: T3Mapping.projects(shell: shellValue(), sessions: sessions),
            subagentsByParent: indexed.subagentsByParent
        )
    }

    /// 手动下拉刷新时主动向 T3 拉取最新配置与完整 Shell 快照；若现有长连接已半死，自动触发重连。
    private func forceSyncFromServer() async throws {
        guard let source = client, activeHostKey == pairedHostKey else {
            try await ensureConnected()
            return
        }
        let subscription = await source.subscription("orchestration.subscribeShell", payload: T3ShellWire.sparseRequest)
        do {
            async let freshConfig = call("server.getConfig", payload: .object([:]), timeoutSeconds: 8)
            async let freshSnapshot = Self.awaitFullShell(subscription.stream, attempt: 1)
            let snapshot = try await freshSnapshot
            guard client === source else {
                await source.cancelSubscription(subscription)
                return
            }
            handleShellValue(snapshot, from: source)
            startShellSubscription(on: source, existing: subscription.stream)
            if let rawConfig = try? await freshConfig, client === source {
                let nextConfig = rawConfig.field("config") ?? rawConfig
                let streamFields: CodeJSONValue = .object([
                    "usageLimitSources": config?.field("usageLimitSources") ?? .array([])
                ])
                config = T3Mapping.configuration(nextConfig, previous: streamFields)
                resumeConfigWaiters()
                persistRoutes()
                notifyShellObservers()
                notifyUsageAccountsObservers()
            }
        } catch is CancellationError {
            await source.cancelSubscription(subscription)
            throw CancellationError()
        } catch {
            await source.cancelSubscription(subscription)
            let failure = mapped(error)
            if client === source, isRetryableError(failure) {
                handleUnexpectedDrop(for: source)
                retryTimer?.cancel()
                retryTimer = nil
                try await ensureConnected()
                return
            }
            throw failure
        }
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
        let targetThreadId = UUID().uuidString
        let response = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.fork"),
                "createdBy": .string("user"),
                "creationSource": .string("mobile"),
                "sourceThreadId": .string(sessionId),
                "targetThreadId": .string(targetThreadId),
                "sourcePoint": .object(["type": .string("latest_stable")]),
            ])
        )
        return response.t3String("targetThreadId") ?? response.t3String("threadId") ?? response.t3String("id") ?? targetThreadId
    }

    func mergeBackThread(sessionId: String, targetId: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.merge_back"),
                "createdBy": .string("user"),
                "creationSource": .string("mobile"),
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

    struct T3DirectoryEntry: Identifiable, Sendable, Hashable {
        let name: String
        let fullPath: String
        var id: String { fullPath }
    }

    struct T3BrowseResult: Sendable {
        let parentPath: String
        let entries: [T3DirectoryEntry]
    }

    func browseDirectory(partialPath: String, cwd: String? = nil) async throws -> T3BrowseResult {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "partialPath": .string(partialPath),
        ]
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["cwd"] = .string(cwd)
        }
        let result = try await call("filesystem.browse", payload: .object(payload))
        let parentPath = result.t3String("parentPath") ?? partialPath
        let entries: [T3DirectoryEntry] = result.t3Array("entries").compactMap { item in
            guard let name = item.t3String("name"),
                  let fullPath = item.t3String("fullPath") else { return nil }
            return T3DirectoryEntry(name: name, fullPath: fullPath)
        }
        return T3BrowseResult(parentPath: parentPath, entries: entries)
    }

    func createNewProject(name: String) async throws -> String {
        try await ensureConnected()
        let result = try await call(
            "projects.createNew",
            payload: .object([
                "name": .string(name),
            ])
        )
        return result.t3String("projectId") ?? UUID().uuidString
    }

    func startProjectClone(
        title: String,
        destinationPath: String,
        remoteUrl: String? = nil,
        provider: String? = nil,
        repository: String? = nil,
        cloneProtocol: String? = nil
    ) async throws -> String {
        try await ensureConnected()
        let id = UUID().uuidString
        var payload: [String: CodeJSONValue] = [
            "projectId": .string(id),
            "title": .string(title),
            "createdAt": .string(ISO8601DateFormatter().string(from: Date())),
            "destinationPath": .string(destinationPath),
        ]
        if let remoteUrl, !remoteUrl.isEmpty {
            payload["remoteUrl"] = .string(remoteUrl)
        }
        if let provider, !provider.isEmpty {
            payload["provider"] = .string(provider)
        }
        if let repository, !repository.isEmpty {
            payload["repository"] = .string(repository)
        }
        if let cloneProtocol, !cloneProtocol.isEmpty {
            payload["protocol"] = .string(cloneProtocol)
        }
        let result = try await call("projectClone.start", payload: .object(payload))
        return result.t3String("projectId") ?? id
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

    func organizeThreads(
        ids: [String], action: CodeBulkTriage, expectedHost: String
    ) async throws -> CodeBulkTriageResult {
        var seen = Set<String>()
        let selected = ids.filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !selected.isEmpty, selected.count <= CodeBulkTriage.selectionLimit else { throw T3CodeError.invalidResponse }
        guard expectedHost == pairedHostKey, !Task.isCancelled, !bulkTriageInProgress else {
            throw T3CodeError.disconnected
        }
        bulkTriageInProgress = true
        defer { bulkTriageInProgress = false }
        try await ensureConnected()
        guard let source = client, expectedHost == pairedHostKey, activeHostKey == expectedHost else {
            throw T3CodeError.disconnected
        }
        var result = CodeBulkTriageResult()
        for (index, id) in selected.enumerated() {
            // A connection change does not move remaining actions to another device.
            guard !Task.isCancelled, source === client, expectedHost == pairedHostKey,
                  activeHostKey == expectedHost else {
                result.unattempted += selected.count - index
                break
            }
            guard let row = rows[id], action.payload(for: row, id: id, now: .now) != nil else {
                result.skipped += 1
                continue
            }
            if action.needsIdleProjection {
                do {
                    let projection = try await call("orchestration.getThreadProjection", payload: .object([
                        "threadId": .string(id), "fields": .array([.string("runs"), .string("runtimeRequests")])
                    ]), timeoutSeconds: 8)
                    guard CodeBulkTriage.safeIdleProjection(projection) else {
                        result.skipped += 1
                        continue
                    }
                } catch {
                    if Self.bulkTransportIsUnconfirmed(error) || source !== client || expectedHost != pairedHostKey {
                        result.unattempted += selected.count - index
                        break
                    }
                    result.rejected += 1
                    continue
                }
            }
            guard !Task.isCancelled, source === client, expectedHost == pairedHostKey,
                  activeHostKey == expectedHost else {
                result.unattempted += selected.count - index
                break
            }
            guard let latest = rows[id], let payload = action.payload(for: latest, id: id, now: .now) else {
                result.skipped += 1
                continue
            }
            do {
                _ = try await call("orchestration.dispatchCommand", payload: payload, timeoutSeconds: 8)
                result.confirmed += 1
            } catch {
                if Self.bulkTransportIsUnconfirmed(error) || source !== client || expectedHost != pairedHostKey {
                    // The command may already have reached T3. Do not replay an ambiguous mutation.
                    result.unconfirmed += 1
                    result.unattempted += selected.count - index - 1
                    break
                }
                result.rejected += 1
            }
        }
        return result
    }

    private static func bulkTransportIsUnconfirmed(_ error: Error) -> Bool {
        if error is CancellationError || error is URLError { return true }
        if let error = error as? T3CodeError {
            switch error {
            case .disconnected, .timeout: return true
            default: break
            }
        }
        return false
    }

    // MARK: - 消息队列

    func changeQueue(sessionId: String, expectedHost: String, change: T3QueueChange) async throws {
        try Task.checkCancellation()
        guard expectedHost == pairedHostKey else { throw T3CodeError.disconnected }
        try await ensureConnected()
        guard expectedHost == pairedHostKey, activeHostKey == expectedHost else { throw T3CodeError.disconnected }
        try await ensureThread(sessionId)
        try Task.checkCancellation()
        guard expectedHost == pairedHostKey, activeHostKey == expectedHost, let source = client,
              let subscription = threadStreams[sessionId]?.subscription else { throw T3CodeError.disconnected }

        guard queueOperations[sessionId] == nil else { throw T3CodeError.queueBusy }
        let pending = UUID()
        queueOperations[sessionId] = pending
        defer { if queueOperations[sessionId] == pending { queueOperations[sessionId] = nil } }

        // Wait for the acknowledged order before interpreting a second up/down gesture.
        if let receipt = queueReceipts[sessionId], receipt.subscription == subscription {
            let deadline = ContinuousClock.now + .milliseconds(600)
            while (threadStreams[sessionId]?.serverSequence ?? 0) < receipt.sequence {
                guard source === client, activeHostKey == expectedHost, pairedHostKey == expectedHost,
                      threadStreams[sessionId]?.subscription == subscription else { throw T3CodeError.disconnected }
                if ContinuousClock.now >= deadline {
                    // A legacy or stalled peer may acknowledge without delivering the
                    // corresponding update. Repair only this subscription; do not resend.
                    if let stalled = threadStreams[sessionId], stalled.subscription == subscription {
                        stalled.task?.cancel()
                        threadStreams[sessionId]?.hasSnapshot = false
                        startThreadSubscription(sessionId)
                    }
                    throw T3CodeError.queueBusy
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        guard source === client, activeHostKey == expectedHost, pairedHostKey == expectedHost,
              let state = threadStreams[sessionId], state.subscription == subscription else { throw T3CodeError.disconnected }
        let thread = threadRow(sessionId) ?? state.projection?.field("thread")
        guard thread?.t3String("archivedAt") == nil, thread?.t3String("deletedAt") == nil else {
            throw T3CodeError.queueChanged
        }
        if let runID = change.runID, !state.queuedRuns.contains(where: { $0.id == runID }) {
            throw T3CodeError.queueChanged
        }

        var fields: [String: CodeJSONValue] = [
            "commandId": .string(pending.uuidString), "threadId": .string(sessionId)
        ]
        let activeRun = state.runs.values
            .filter { ["preparing", "starting", "running", "waiting"].contains($0.t3String("status") ?? "") }
            .max { ($0.t3Int("ordinal") ?? 0) < ($1.t3Int("ordinal") ?? 0) }
        switch change {
        case .edit(let id, let text):
            guard !state.approvals.values.contains(where: { $0.request.questions?.isEmpty == false }) else {
                throw T3CodeError.queueChanged
            }
            fields["type"] = .string("queued-run.edit")
            fields["runId"] = .string(id)
            let message = state.runs[id]?.t3String("userMessageId").flatMap { state.messages[$0] }
            let references = CodeFileQuote.references(in: message?.t3String("text") ?? "", context: message?.field("context"))
                .map(\.reference).filter { !text.contains($0) }
            fields["text"] = .string(([text] + references).joined(separator: "\n\n"))
        case .cancel(let id):
            fields["type"] = .string("queued-run.cancel")
            fields["runId"] = .string(id)
        case .move(let id, let up):
            guard let destination = T3QueueChange.destination(id, up: up, queue: state.queuedRuns.map(\.id)) else { return }
            fields["type"] = .string("queued-run.reorder")
            fields["runId"] = .string(id)
            fields["beforeRunId"] = destination
        case .start(let id):
            guard activeRun == nil, !state.status.running else { throw T3CodeError.queueChanged }
            fields["type"] = .string("queued-run.start")
            fields["runId"] = .string(id)
        case .promote(let id):
            guard let target = activeRun?.t3String("id") ?? thread?.t3String("activeRunId"), target != id else {
                throw T3CodeError.queueChanged
            }
            fields["type"] = .string("queued-message.promote-to-steer")
            fields["queuedRunId"] = .string(id)
            fields["targetRunId"] = .string(target)
        case .resume:
            guard !state.queuedRuns.isEmpty else { return }
            fields["type"] = .string("queue.resume")
        }
        let result = try await call("orchestration.dispatchCommand", payload: .object(fields))
        if let sequence = result.t3Int("sequence"), threadStreams[sessionId]?.subscription == subscription {
            queueReceipts[sessionId] = (subscription, sequence)
        }
    }

    func modelCatalog() async throws -> CodeModelCatalog? {
        try await ensureConnected()
        await waitForInitialConfig()
        return catalog
    }

    /// 和桌面端一样，只提交本次改变的星标，不回写整份旧收藏。
    func setFavorite(_ item: CodeFavoriteModel, favorite: Bool) async throws -> [CodeFavoriteModel] {
        try await ensureConnected()
        await waitForInitialConfig()
        guard let currentClient = client, config != nil else { throw T3CodeError.disconnected }
        let response = try await call("server.updateSettings", payload: .object([
            "patch": T3Mapping.favoritePatch(item, favorite: favorite)
        ]))
        guard client === currentClient, var current = config?.objectValue else { throw T3CodeError.disconnected }
        let settings = response.field("settings") ?? response
        if let favorites = settings.field("favorites") {
            var fields = config.flatMap(T3Mapping.settings)?.objectValue ?? [:]
            fields["favorites"] = favorites
            current["settings"] = .object(fields)
            config = .object(current)
            notifyShellObservers()
        }
        guard let result = catalog?.favorites, result.contains(where: { $0.id == item.id }) == favorite else {
            throw T3CodeError.invalidResponse
        }
        return result
    }

    /// 更新单个会话的限额恢复配置（重置后自动继续 / 稍后处理）。
    func updateLimitRecovery(
        sessionId: String,
        runId: String,
        resetAt: String,
        autoResume: Bool,
        snooze: Bool? = nil
    ) async throws {
        try await ensureConnected()
        let payload = T3Mapping.limitRecoveryCommandPayload(
            threadId: sessionId,
            runId: runId,
            resetAt: resetAt,
            autoResume: autoResume,
            snooze: snooze
        )
        _ = try await call("orchestration.dispatchCommand", payload: payload)
    }

    /// 更新 T3 全局「限额重置后自动继续」开关。
    func setAutoResumeLimitedThreads(_ enabled: Bool) async throws -> Bool {
        try await ensureConnected()
        await waitForInitialConfig()
        guard let currentClient = client, config != nil else { throw T3CodeError.disconnected }
        let response = try await call("server.updateSettings", payload: .object([
            "patch": T3Mapping.autoResumeSettingPatch(enabled)
        ]))
        guard client === currentClient, var current = config?.objectValue else { throw T3CodeError.disconnected }
        let updatedSettings = response.field("settings") ?? response
        var fields = config.flatMap(T3Mapping.settings)?.objectValue ?? [:]
        let resolved = updatedSettings.t3Bool("autoResumeLimitedThreads") ?? enabled
        fields["autoResumeLimitedThreads"] = .bool(resolved)
        current["settings"] = .object(fields)
        config = .object(current)
        notifyShellObservers()
        return resolved
    }

    func currentAutoResumeLimitedThreads() -> Bool {
        T3Mapping.autoResumeLimitedThreads(config: config)
    }

    // MARK: - 建议下一条提示词（Prompt Suggestions）

    func currentPromptSuggestionsEnabled() -> Bool {
        // 对齐 T3 settings schema：promptSuggestionsEnabled 默认值为 true。
        config.flatMap(T3Mapping.settings)?.t3Bool("promptSuggestionsEnabled") ?? true
    }

    func setPromptSuggestionsEnabled(_ enabled: Bool) async throws -> Bool {
        try await ensureConnected()
        await waitForInitialConfig()
        guard let currentClient = client, config != nil else { throw T3CodeError.disconnected }
        let response = try await call("server.updateSettings", payload: .object([
            "patch": .object(["promptSuggestionsEnabled": .bool(enabled)])
        ]))
        guard client === currentClient, var current = config?.objectValue else { throw T3CodeError.disconnected }
        let updatedSettings = response.field("settings") ?? response
        var fields = config.flatMap(T3Mapping.settings)?.objectValue ?? [:]
        let resolved = updatedSettings.t3Bool("promptSuggestionsEnabled") ?? enabled
        fields["promptSuggestionsEnabled"] = .bool(resolved)
        current["settings"] = .object(fields)
        config = .object(current)
        notifyShellObservers()
        return resolved
    }

    func promptSuggestionStream(sessionId: String) async throws -> AsyncThrowingStream<CodePromptSuggestion?, Error> {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        let raw = await client.subscribe("orchestration.subscribePromptSuggestion", payload: .object([
            "threadId": .string(sessionId)
        ]))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in raw {
                        let target = value.field("suggestion") ?? value
                        if case .null = target {
                            continuation.yield(nil)
                        } else if let rawText = target.t3String("text"),
                                  let text = CodePromptSuggestion.normalizedText(rawText) {
                            let runId = target.t3String("runId") ?? target.t3String("id") ?? text
                            continuation.yield(CodePromptSuggestion(runId: runId, text: text))
                        } else {
                            continuation.yield(nil)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 命令实时输出流

    func commandOutputStream(sessionId: String, itemId: String) async throws -> AsyncThrowingStream<CodeCommandOutputChunk, Error> {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        let raw = await client.subscribe("orchestration.subscribeCommandOutput", payload: .object([
            "threadId": .string(sessionId),
            "itemId": .string(itemId),
        ]))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in raw {
                        let kind = value.t3String("kind") ?? "replace"
                        let text = value.t3String("text") ?? ""
                        let truncated = value.t3Bool("truncated") ?? false
                        let running = value.t3Bool("running") ?? true
                        continuation.yield(CodeCommandOutputChunk(kind: kind, text: text, truncated: truncated, running: running))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - 回滚检查点、标签与分组

    func latestCheckpointInfo(sessionId: String) -> (checkpointId: String, scopeId: String)? {
        // 对齐 T3 checkpoint schema（xE）：必须取 status == "ready" 且具备真实 scopeId 的最新检查点。
        let checkpoints = threadStreams[sessionId]?.projection?.t3Array("checkpoints") ?? []
        for checkpoint in checkpoints.reversed() {
            let status = checkpoint.t3String("status")
            guard status == nil || status == "ready" else { continue }
            guard let checkpointId = checkpoint.t3String("id") ?? checkpoint.t3String("checkpointId"),
                  !checkpointId.isEmpty,
                  let scopeId = checkpoint.t3String("scopeId"),
                  !scopeId.isEmpty else {
                continue
            }
            return (checkpointId, scopeId)
        }
        return nil
    }

    func rollbackLatestCheckpoint(sessionId: String, restoreFiles: Bool = true) async throws {
        try await ensureConnected()
        guard let info = latestCheckpointInfo(sessionId: sessionId) else {
            throw T3ClientError.serverFailure("当前会话没有可撤销的检查点。")
        }
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("checkpoint.rollback"),
                "threadId": .string(sessionId),
                "scopeId": .string(info.scopeId),
                "checkpointId": .string(info.checkpointId),
                "restoreFiles": .bool(restoreFiles),
            ])
        )
    }

    func setThreadTag(sessionId: String, tag: String, tagged: Bool) async throws {
        try await ensureConnected()
        // 对齐 T3 AHe schema：<= 64 字符且不含控制字符（\p{Cc}）。
        let stripped = String(tag.unicodeScalars.filter { $0.properties.generalCategory != .control })
        let clean = String(stripped.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        guard !clean.isEmpty else { return }
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.tag.set"),
                "threadId": .string(sessionId),
                "tag": .string(clean),
                "tagged": .bool(tagged),
            ])
        )
    }

    func setThreadGroup(sessionId: String, group: (id: String, name: String, icon: String?)?) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("thread.group.set"),
            "threadId": .string(sessionId),
        ]
        if let group {
            // 对齐 T3 YT schema：id 仅允许 [a-zA-Z0-9_-] 且 <= 64 字符；name 不含控制字符且 <= 80 字符。
            let sanitizedId = String(
                group.id.unicodeScalars
                    .filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") }
                    .prefix(64)
            )
            let cleanName = String(
                group.name.unicodeScalars
                    .filter { $0.properties.generalCategory != .control }
            ).trimmingCharacters(in: .whitespacesAndNewlines)
            let boundedName = String(cleanName.prefix(80))
            guard !sanitizedId.isEmpty, !boundedName.isEmpty else {
                throw T3CodeError.invalidResponse
            }
            var groupObj: [String: CodeJSONValue] = [
                "id": .string(sanitizedId),
                "name": .string(boundedName),
            ]
            // 对齐 T3 thread.group icon schema（vS）：必须是带 kind 的对象，不能传裸字符串。
            if let icon = group.icon?.trimmingCharacters(in: .whitespacesAndNewlines), !icon.isEmpty {
                groupObj["icon"] = .object([
                    "kind": .string("emoji"),
                    "emoji": .string(icon),
                ])
            }
            payload["group"] = .object(groupObj)
        } else {
            payload["group"] = .null
        }
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    // MARK: - 工作流（Workflows）

    func workflowCountsStream() async throws -> AsyncThrowingStream<CodeWorkflowCounts, Error> {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        let raw = await client.subscribe("workflows.counts", payload: .object([:]))
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await value in raw {
                        let counts = CodeWorkflowCounts(
                            needsYou: value.t3Int("needsYou") ?? 0,
                            active: value.t3Int("active") ?? 0,
                            total: value.t3Int("total") ?? 0
                        )
                        continuation.yield(counts)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func workflowsStream() async throws -> AsyncThrowingStream<CodeJSONValue, Error> {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        return await client.subscribe("workflows.subscribe", payload: .object(["changes": .bool(true)]))
    }

    func getWorkflowDetail(runId: String) async throws -> CodeWorkflowDetail {
        try await ensureConnected()
        let value = try await call("workflows.get", payload: .object(["runId": .string(runId)]))
        let runVal = value.field("run") ?? value
        let run = Self.parseWorkflowRun(runVal) ?? CodeWorkflowRun(
            id: runId, workflowName: "", title: runId, status: "unknown",
            summary: nil, currentStep: nil, updatedAt: nil, createdAt: nil
        )
        // 对齐 T3 WorkflowStep schema（Frt）：name / kind / status / detail / said。
        let steps = value.t3Array("steps").enumerated().map { idx, step in
            let name = step.t3String("name") ?? step.t3String("title") ?? "步骤 \(idx + 1)"
            let detailText = step.t3String("detail") ?? step.t3String("said") ?? step.t3String("summary") ?? step.t3String("output")
            return CodeWorkflowStep(
                id: "\(name)-\(idx)",
                name: name,
                status: step.t3String("status") ?? "unknown",
                summary: detailText
            )
        }
        let questions = value.t3Array("questions").compactMap(Self.parseWorkflowQuestion)
        return CodeWorkflowDetail(run: run, steps: steps, questions: questions)
    }

    func answerWorkflowQuestion(runId: String, name: String, choice: String, reason: String?) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "runId": .string(runId),
            "name": .string(name),
            "choice": .string(choice),
        ]
        if let reason, !reason.isEmpty { payload["reason"] = .string(reason) }
        _ = try await call("workflows.answer", payload: .object(payload))
    }

    func resumeWorkflow(runId: String) async throws {
        try await ensureConnected()
        _ = try await call("workflows.resume", payload: .object(["runId": .string(runId)]))
    }

    func cancelWorkflow(runId: String, reason: String? = nil) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = ["runId": .string(runId)]
        if let reason, !reason.isEmpty { payload["reason"] = .string(reason) }
        _ = try await call("workflows.cancel", payload: .object(payload))
    }

    nonisolated static func parseWorkflowRun(_ value: CodeJSONValue) -> CodeWorkflowRun? {
        // 对齐 T3 WorkflowRun schema（BO）：runId / workflow / title / status / detail / progress.step.name / startedAt / updatedAt。
        guard let id = value.t3String("runId") ?? value.t3String("id") else { return nil }
        let workflowName = value.t3String("workflow") ?? value.t3String("workflowName") ?? ""
        let title = value.t3String("title") ?? workflowName
        let status = value.t3String("status") ?? "unknown"
        let progressStep = value.field("progress")?.field("step")?.t3String("name")
        return CodeWorkflowRun(
            id: id,
            workflowName: workflowName,
            title: title,
            status: status,
            summary: value.t3String("detail") ?? value.t3String("summary"),
            currentStep: progressStep ?? value.t3String("currentStep"),
            updatedAt: value.t3String("updatedAt"),
            createdAt: value.t3String("startedAt") ?? value.t3String("createdAt")
        )
    }

    nonisolated static func parseWorkflowQuestion(_ value: CodeJSONValue) -> CodeWorkflowQuestion? {
        // 对齐 T3 WorkflowQuestion schema（VO + n5t）：title / choices / data.body 全部位于 request 字段内。
        guard let runId = value.t3String("runId"),
              let name = value.t3String("name") else { return nil }
        let id = "\(runId)::\(name)"
        let request = value.field("request")
        let rawChoices = request?.t3Array("choices") ?? []
        let fallbackChoices = rawChoices.isEmpty ? value.t3Array("choices") : rawChoices
        let choices = fallbackChoices.compactMap { item -> String? in
            if let s = item.stringValue { return s }
            return item.t3String("value") ?? item.t3String("label")
        }
        let title = request?.t3String("title") ?? value.t3String("title") ?? name
        let prompt = request?.field("data")?.t3String("body")
            ?? request?.t3String("body")
            ?? request?.t3String("prompt")
            ?? value.t3String("prompt")
            ?? ""
        return CodeWorkflowQuestion(
            id: id,
            runId: runId,
            name: name,
            title: title,
            prompt: prompt,
            choices: choices,
            createdAt: value.t3String("askedAt") ?? value.t3String("createdAt")
        )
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
        guard let state = threadStreams[id] else { throw T3CodeError.disconnected }
        let detail = try buildDetail(threadId: id, state: state)
        threadStreams[id]?.needsInitialSync = false
        if state.hasMoreHistory {
            let visibleCount = detail.timeline.filter {
                $0.role == "user" || $0.isPrimaryAssistantText || $0.itemKind == "proposed_plan"
            }.count
            if visibleCount < 8 {
                let host = pairedHostKey
                Task { [weak self] in
                    await self?.backfillThinInitialTimelineAndSync(threadId: id, expectedHost: host, maxPages: 2)
                }
            }
        }
        return (detail, routeLabel)
    }

    /// 当有界快照里的近期工作步数很多、挤得主对话只有 1~2 条可见气泡时，在后台静默向前补拉历史并推送同步，不再阻塞首屏打开。
    private func backfillThinInitialTimelineAndSync(threadId: String, expectedHost: String, maxPages: Int = 2) async {
        var didLoadAny = false
        for _ in 0..<maxPages {
            guard expectedHost == pairedHostKey, activeHostKey == expectedHost,
                  let state = threadStreams[threadId], state.hasMoreHistory else { break }
            let visibleCount = timelineItems(threadId: threadId, state: state).filter {
                $0.role == "user" || $0.isPrimaryAssistantText || $0.itemKind == "proposed_plan"
            }.count
            if visibleCount >= 8 { break }
            let beforeCount = state.items.count
            guard let (_, hasMore) = try? await loadOlderHistory(sessionId: threadId, expectedHost: expectedHost) else { break }
            if (threadStreams[threadId]?.items.count ?? 0) > beforeCount {
                didLoadAny = true
            }
            if !hasMore { break }
        }
        if didLoadAny, expectedHost == pairedHostKey, activeHostKey == expectedHost,
           let state = threadStreams[threadId], !state.consumers.isEmpty {
            emitTimelineSync(threadId: threadId, state: state)
        }
    }

    func loadOlderHistory(
        sessionId: String, oldestVisibleID: String? = nil, expectedHost: String? = nil
    ) async throws -> (items: [CodeTimelineItem], hasMore: Bool) {
        let host = expectedHost ?? pairedHostKey
        try Task.checkCancellation()
        guard host == pairedHostKey else { throw T3CodeError.disconnected }
        try await ensureConnected()
        guard host == pairedHostKey, activeHostKey == host else { throw T3CodeError.disconnected }
        try await ensureThread(sessionId)
        try Task.checkCancellation()
        guard host == pairedHostKey, activeHostKey == host, let source = client, let baseURL = activeBaseURL,
              let initial = threadStreams[sessionId].map({
                  (cursor: $0.historyCursor, more: $0.hasMoreHistory, subscription: $0.subscription, revision: $0.snapshotRevision)
              }) else {
            throw T3CodeError.disconnected
        }
        guard initial.more, let cursor = initial.cursor, !cursor.isEmpty else {
            guard let state = threadStreams[sessionId] else { throw T3CodeError.disconnected }
            return (historyRows(threadId: sessionId, state: state, oldestVisibleID: oldestVisibleID), false)
        }
        let segmentCharacters = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
        let threadPrefix = baseURL.appendingPathComponent("api/orchestration/threads")
        guard sessionId != ".", sessionId != "..",
              let encodedId = sessionId.addingPercentEncoding(withAllowedCharacters: segmentCharacters),
              var components = URLComponents(url: threadPrefix, resolvingAgainstBaseURL: false) else {
            throw T3CodeError.invalidResponse
        }
        components.percentEncodedPath += "/\(encodedId)/history"
        components.queryItems = [URLQueryItem(name: "cursor", value: cursor)]
        guard let requestURL = components.url else { throw T3CodeError.invalidResponse }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(T3Client.protocolVersion), forHTTPHeaderField: "x-t3-orchestration-protocol")
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let key = HistoryDownloadKey(subscription: initial.subscription, snapshotRevision: initial.revision, cursor: cursor)
        let page: CodeJSONValue
        do {
            page = try await downloadHistory(request, key: key)
        } catch {
            try Task.checkCancellation()
            guard client === source, pairedHostKey == host,
                  threadStreams[sessionId]?.subscription == initial.subscription,
                  threadStreams[sessionId]?.snapshotRevision == initial.revision else {
                throw T3CodeError.disconnected
            }
            throw error
        }
        try Task.checkCancellation()
        guard client === source, activeHostKey == host, pairedHostKey == host,
              let current = threadStreams[sessionId].map({
                  (cursor: $0.historyCursor, more: $0.hasMoreHistory, subscription: $0.subscription, revision: $0.snapshotRevision)
              }),
              current.subscription == initial.subscription, current.revision == initial.revision else {
            throw T3CodeError.disconnected
        }
        // No page may roll a cursor back or replace newer live rows.
        guard current.cursor == cursor else {
            guard let state = threadStreams[sessionId] else { throw T3CodeError.disconnected }
            return (timelineItems(threadId: sessionId, state: state), current.more)
        }
        guard let pageItems = page.field("items")?.arrayValue else { throw T3CodeError.invalidResponse }
        let nextCursor = page.t3String("nextCursor")
        let hasMore = page.t3Bool("hasMoreHistory") ?? (nextCursor != nil)
        if hasMore && (nextCursor == nil || nextCursor == cursor) { throw T3CodeError.invalidResponse }
        guard var state = threadStreams.removeValue(forKey: sessionId) else { throw T3CodeError.disconnected }
        let rawPageItems = pageItems.map { $0.field("item") ?? $0 }
        let affectedAnswers = Set(rawPageItems.compactMap { item -> String? in
            guard let key = T3AsyncAnswerIndex.questionAnswerMessageID(item),
                  let id = item.t3String("id"), state.items[id] == nil else { return nil }
            return key
        })
        let observedAnswers = knownAsyncAnswers(affectedAnswers, in: state)
        let previousBindings = asyncAnswerBindings(observedAnswers, in: state)
        let added = T3TurnItemOrder.mergePage(rawPageItems, items: &state.items, order: &state.order)
        for id in added {
            let item = state.items[id]
            indexUserItem(item, state: &state)
            state.runtimeItems.replace(id: id, previous: nil, current: item)
            state.asyncAnswers.replace(itemID: id, previous: nil, current: item)
        }
        for message in page.t3Array("messages") {
            if let id = message.t3String("id"), state.messages[id] == nil { state.messages[id] = message }
        }
        state.historyCursor = hasMore ? nextCursor : nil
        state.hasMoreHistory = hasMore
        threadStreams[sessionId] = state
        if !observedAnswers.isEmpty, previousBindings != asyncAnswerBindings(observedAnswers, in: state) {
            // The loaded question can now fold a duplicate already visible
            // in the current timeline, which a simple prefix cannot delete.
            emitTimelineSync(threadId: sessionId, state: state)
        }
        return (
            historyRows(threadId: sessionId, state: state, oldestVisibleID: oldestVisibleID, added: added),
            state.hasMoreHistory
        )
    }

    private func downloadHistory(_ request: URLRequest, key: HistoryDownloadKey) async throws -> CodeJSONValue {
        if let inFlight = historyDownloads[key] { return try await inFlight.task.value }
        let session = session
        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw T3CodeError.httpStatus(code, String(data: data, encoding: .utf8) ?? "")
            }
            try Task.checkCancellation()
            return try JSONDecoder().decode(CodeJSONValue.self, from: data)
        }
        historyDownloads[key] = HistoryDownload(id: id, task: task)
        defer { if historyDownloads[key]?.id == id { historyDownloads.removeValue(forKey: key) } }
        return try await task.value
    }

    private func cancelHistoryDownloads(subscription: UUID) {
        let keys = historyDownloads.keys.filter { $0.subscription == subscription }
        for key in keys { historyDownloads.removeValue(forKey: key)?.task.cancel() }
    }

    private func historyRows(
        threadId: String, state: ThreadStream, oldestVisibleID: String?, added: Set<String> = []
    ) -> [CodeTimelineItem] {
        // Usual case: the new page is a settled prefix. Return the still-unseen
        // prefix, including any earlier page committed during a cancelled UI read.
        // Shared/overlapping history and legacy messages still use the full projection.
        if let oldestVisibleID, let boundary = state.order.firstIndex(of: oldestVisibleID) {
            let prefix = state.order[..<boundary]
            if added.isSubset(of: prefix) { return timelineItems(threadId: threadId, state: state, ids: prefix) }
        }
        return timelineItems(threadId: threadId, state: state)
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
        await waitForInitialConfig()
        let row = threadRow(id)
        let providerId = row?.field("modelSelection")?.t3String("instanceId") ?? row?.t3String("providerInstanceId")
        let provider = config?.t3Array("providers").first { $0.t3String("instanceId") == providerId }
        return CodeSessionResourcesResponse(
            commands: T3Mapping.commands(config: config, provider: providerId),
            models: providerId.flatMap { catalog?.visible($0) } ?? [],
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

    /// 校验当前线程仍待用户回答，按服务器给出的原始选项值提交（支持按问题附带附件）。
    func respondQuestions(
        sessionId: String,
        requestId: String,
        answers: [String: [String]],
        attachmentsByQuestionId: [String: [CodeAttachmentUpload]] = [:]
    ) async throws {
        try await ensureConnected()
        let context = try currentApproval(threadID: sessionId, requestID: requestId)
        guard context.kind == "user_input", let questions = context.request.questions,
              let encoded = T3RuntimeReplyBook.encodedAnswers(answers, questions: questions) else {
            throw T3CodeError.invalidApproval
        }
        var fields: [String: CodeJSONValue] = ["answers": encoded]
        if !attachmentsByQuestionId.isEmpty {
            var encodedAttachments: [String: CodeJSONValue] = [:]
            for (qid, uploads) in attachmentsByQuestionId where !uploads.isEmpty {
                var list: [CodeJSONValue] = []
                for uploadItem in uploads {
                    let attachmentId: String
                    let sizeBytes: Int
                    if let existingId = uploadItem.uploadedAttachmentId, !existingId.isEmpty {
                        attachmentId = existingId
                        sizeBytes = uploadItem.uploadedSizeBytes ?? Data(base64Encoded: uploadItem.dataBase64)?.count ?? 0
                    } else {
                        let uploaded = try await uploadAttachment(uploadItem)
                        attachmentId = uploaded.attachmentId
                        sizeBytes = uploaded.sizeBytes
                    }
                    list.append(.object([
                        "type": .string(uploadItem.kind == "image" ? "image" : "file"),
                        "id": .string(attachmentId),
                        "name": .string(uploadItem.name),
                        "mimeType": .string(uploadItem.mimeType),
                        "sizeBytes": .int(sizeBytes),
                    ]))
                }
                if !list.isEmpty {
                    encodedAttachments[qid] = .array(list)
                }
            }
            if !encodedAttachments.isEmpty {
                fields["attachmentsByQuestionId"] = .object(encodedAttachments)
            }
        }
        try await submitRuntimeReply(threadID: sessionId, requestID: requestId,
                                     type: "runtime-request.respond", fields: fields)
    }

    /// 按需拉取被服务端省略正文的 turnItem（`outputOmitted` / `diffOmitted` / `textOmitted` / `resultOmitted` / `filesOmitted`）。
    func fetchTurnItemDetail(threadId: String, itemId: String) async throws -> CodeTimelineItem? {
        try await ensureConnected()
        try Task.checkCancellation()
        let initial = threadStreams[threadId].map {
            (subscription: $0.subscription, snapshot: $0.snapshotRevision, item: $0.items[itemId])
        }
        let response = try await call(
            "orchestration.getTurnItem",
            payload: .object([
                "threadId": .string(threadId),
                "itemId": .string(itemId),
            ]),
            timeoutSeconds: 15
        )
        try Task.checkCancellation()
        guard let rawItem = response.field("item"), !rawItem.isNull else { return nil }
        guard rawItem.t3String("id") == itemId else { throw T3CodeError.invalidResponse }
        if let initial {
            guard var state = threadStreams[threadId], state.subscription == initial.subscription,
                  state.snapshotRevision == initial.snapshot else { return nil }
            let current = state.items[itemId]
            if current != initial.item {
                let currentItem = current.flatMap { timelineEntry($0, threadId: threadId, state: state)?.item }
                let currentOmitted = currentItem.map { $0.isContentOmitted || $0.toolCall?.isContentOmitted == true } ?? false
                let rawDate = T3Mapping.date(rawItem.t3String("updatedAt"))
                let currentDate = current.flatMap { T3Mapping.date($0.t3String("updatedAt")) }
                let rawItemOlder = if let rawDate, let currentDate {
                    rawDate < currentDate
                } else {
                    rawDate == nil && currentDate != nil
                }
                if !currentOmitted || rawItemOlder { return currentItem }
            }
            if let current {
                if let receivedAt = T3Mapping.date(rawItem.t3String("updatedAt")),
                   let lastSeenAt = T3Mapping.date(current.t3String("updatedAt")), receivedAt < lastSeenAt {
                    return timelineEntry(current, threadId: threadId, state: state)?.item
                }
                // Only update an already-loaded row in this snapshot. Use the
                // normal insert path so relation and order indexes stay in sync.
                if current != rawItem {
                    insert(rawItem, into: &state)
                    threadStreams[threadId] = state
                }
            }
            return timelineEntry(rawItem, threadId: threadId, state: state)?.item
        }
        // A view may have opened a new subscription while this read was pending.
        // Do not overwrite it with a result started against no live snapshot.
        if let state = threadStreams[threadId] {
            return state.items[itemId].flatMap { timelineEntry($0, threadId: threadId, state: state)?.item }
        }
        let row = threadRow(threadId)
        let selection = row?.field("modelSelection")
        let engine = row?.t3String("providerInstanceId") ?? "t3"
        return T3Mapping.timelineEntry(rawItem, model: T3Mapping.modelFullId(selection: selection), engine: engine)?.item
    }

    /// 回复 T3 `secret_request` 凭据请求卡片（支持单值、多字段或拒绝）。
    func answerSecretRequest(
        threadId: String,
        turnItemId: String,
        secret: String? = nil,
        values: [String: String]? = nil,
        decline: Bool = false
    ) async throws {
        try await ensureConnected()
        let answerPayload: CodeJSONValue
        if decline {
            answerPayload = .object(["type": .string("decline")])
        } else if let values, !values.isEmpty {
            let encoded = values.mapValues { CodeJSONValue.string($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            answerPayload = .object([
                "type": .string("save"),
                "values": .object(encoded),
            ])
        } else if let secret = secret?.trimmingCharacters(in: .whitespacesAndNewlines), !secret.isEmpty {
            answerPayload = .object([
                "type": .string("save"),
                "secret": .string(secret),
            ])
        } else {
            throw T3CodeError.invalidApproval
        }
        _ = try await call(
            "secrets.answerRequest",
            payload: .object([
                "threadId": .string(threadId),
                "turnItemId": .string(turnItemId),
                "answer": answerPayload,
            ])
        )
    }

    /// 回复 T3 `feedback_request` 代理反馈上报卡片。
    func answerFeedbackRequest(
        threadId: String,
        turnItemId: String,
        send: Bool,
        includeConversation: Bool = false
    ) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "threadId": .string(threadId),
            "turnItemId": .string(turnItemId),
            "answer": .string(send ? "send" : "decline"),
        ]
        if send {
            payload["includeConversation"] = .bool(includeConversation)
        }
        _ = try await call("agentFeedback.answerRequest", payload: .object(payload))
    }

    /// 回复 T3 `link_request` 跨机关联请求（拒绝等状态记录）。
    func recordLinkRequestDecision(
        threadId: String,
        turnItemId: String,
        info: CodeLinkRequestInfo,
        status: String
    ) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("link_request.record"),
            "threadId": .string(threadId),
            "runId": .string(info.runId ?? ""),
            "nodeId": .string(info.nodeId ?? ""),
            "turnItemId": .string(turnItemId),
            "reason": .string(info.reason),
            "linkStatus": .string(status),
        ]
        if let url = info.url, !url.isEmpty { payload["url"] = .string(url) }
        if let envId = info.environmentId, !envId.isEmpty { payload["environmentId"] = .string(envId) }
        if let label = info.label, !label.isEmpty { payload["label"] = .string(label) }
        if let hint = info.hint, !hint.isEmpty { payload["hint"] = .string(hint) }
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    /// 回复 T3 `handoff_request` 跨机移交请求（拒绝等状态记录）。
    func recordHandoffRequestDecision(
        threadId: String,
        turnItemId: String,
        info: CodeHandoffRequestInfo,
        status: String
    ) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "commandId": .string(UUID().uuidString),
            "type": .string("handoff_request.record"),
            "threadId": .string(threadId),
            "runId": .string(info.runId ?? ""),
            "nodeId": .string(info.nodeId ?? ""),
            "turnItemId": .string(turnItemId),
            "handoffStatus": .string(status),
        ]
        if let envId = info.environmentId, !envId.isEmpty { payload["environmentId"] = .string(envId) }
        if let label = info.label, !label.isEmpty { payload["label"] = .string(label) }
        if let projectId = info.projectId, !projectId.isEmpty { payload["projectId"] = .string(projectId) }
        if let prompt = info.continuationPrompt, !prompt.isEmpty { payload["continuationPrompt"] = .string(prompt) }
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    /// 从 `proposed_plan` 一键按计划实施（传 `sourcePlanRef` 与可选 `freshContext`）。
    func implementPlan(sessionId: String, planId: String, freshContext: Bool) async throws {
        try await ensureConnected()
        let messageId = UUID().uuidString.lowercased()
        let payload: [String: CodeJSONValue] = [
            "commandId": .string("tokenboard:plan:\(messageId)"),
            "type": .string("message.dispatch"),
            "createdBy": .string("user"),
            "creationSource": .string("mobile"),
            "threadId": .string(sessionId),
            "messageId": .string(messageId),
            "text": .string("Implement the proposed plan."),
            "attachments": .array([]),
            "dispatchMode": .object(["type": .string("start_immediately")]),
            "deliveryIntent": .string("auto"),
            "sourcePlanRef": .object([
                "threadId": .string(sessionId),
                "planId": .string(planId),
            ]),
            "freshContext": .bool(freshContext),
        ]
        _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
    }

    /// 读取 MCP App 视图的 HTML/文本资源（`mcpApps.readResource`）。
    func readMcpAppResource(threadId: String, itemId: String, uri: String) async throws -> String {
        try await ensureConnected()
        let result = try await call(
            "mcpApps.readResource",
            payload: .object([
                "threadId": .string(threadId),
                "itemId": .string(itemId),
                "uri": .string(uri),
            ]),
            timeoutSeconds: 15
        )
        for content in result.t3Array("contents") {
            if let text = content.t3String("text"), !text.isEmpty {
                return text
            }
            if let blob = content.t3String("blob"),
               let data = Data(base64Encoded: blob),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
        }
        throw T3CodeError.invalidResponse
    }

    /// 在 MCP App 交互视图里代理调用 MCP 工具（`mcpApps.callTool`）。
    func callMcpAppTool(
        threadId: String,
        itemId: String,
        name: String,
        arguments: [String: CodeJSONValue]
    ) async throws -> CodeJSONValue {
        try await ensureConnected()
        return try await call(
            "mcpApps.callTool",
            payload: .object([
                "threadId": .string(threadId),
                "itemId": .string(itemId),
                "name": .string(name),
                "arguments": .object(arguments),
            ]),
            timeoutSeconds: 30
        )
    }

    func dismissQuestion(sessionId: String, requestId: String) async throws {
        try await ensureConnected()
        let context = try currentApproval(threadID: sessionId, requestID: requestId)
        guard context.kind == "user_input" else { throw T3CodeError.invalidApproval }
        try await submitRuntimeReply(threadID: sessionId, requestID: requestId, type: "thread.user-input.dismiss")
    }

    private func currentApproval(threadID: String, requestID: String) throws -> T3Mapping.ApprovalContext {
        guard let state = threadStreams[threadID], state.hasSnapshot,
              let context = state.approvals[requestID], context.request.sessionId == threadID,
              state.runtimeRequests[requestID]?.t3String("status") == "pending" else { throw T3CodeError.invalidApproval }
        return context
    }

    private func submitRuntimeReply(
        threadID: String, requestID: String, type: String, fields: [String: CodeJSONValue] = [:]
    ) async throws {
        let host = pairedHostKey
        if runtimeRepliesHost != host {
            runtimeReplies = T3RuntimeReplyBook()
            runtimeRepliesHost = host
        }
        let key = T3RuntimeReplyBook.Key(threadID: threadID, requestID: requestID)
        var payload = fields
        payload["type"] = .string(type)
        payload["threadId"] = .string(threadID)
        payload["requestId"] = .string(requestID)
        let id: String
        switch runtimeReplies.begin(key, payload: .object(payload)) {
        case .alreadyAccepted: return
        case .inFlight, .conflictingUnconfirmedReply: throw T3CodeError.approvalReplyUnconfirmed
        case .send(let value): id = value
        }
        payload["commandId"] = .string(id)
        do {
            _ = try await call("orchestration.dispatchCommand", payload: .object(payload))
            if runtimeRepliesHost == host { runtimeReplies.accepted(key, commandID: id) }
        } catch {
            if runtimeRepliesHost == host {
                let localStatus = threadStreams[threadID]?.runtimeRequests[requestID]?.t3String("status")
                // If T3 itself already published a final state, don't resurrect
                // the card or dispatch a second decision after the lost reply.
                if activeHostKey == host, ["resolved", "expired", "cancelled"].contains(localStatus ?? "") {
                    runtimeReplies.accepted(key, commandID: id)
                    return
                }
                let uncertain: Bool
                switch error {
                case T3CodeError.disconnected, T3CodeError.timeout, is URLError, is CancellationError:
                    uncertain = true
                default:
                    uncertain = false
                }
                runtimeReplies.failed(key, commandID: id, ambiguous: uncertain)
            }
            throw error
        }
    }

    /// 工作区改动量：列表行里的 +N −M 用它，按 cwd 取一次就够（多个会话共用同一 worktree）。
    func workingTreeStats(cwd: String, expectedHost: String) async throws -> (added: Int, removed: Int)? {
        try Task.checkCancellation()
        guard expectedHost == pairedHostKey else { throw T3CodeError.disconnected }
        try await ensureConnected()
        try Task.checkCancellation()
        guard expectedHost == pairedHostKey, activeHostKey == expectedHost else { throw T3CodeError.disconnected }
        let result = try await call(
            "vcs.refreshStatus",
            payload: .object(["cwd": .string(cwd), "localOnly": .bool(true)]),
            timeoutSeconds: 8
        )
        guard let tree = result.field("workingTree") else { return nil }
        return (tree.t3Int("insertions") ?? 0, tree.t3Int("deletions") ?? 0)
    }

    func fetchDiff(sessionId: String, path: String? = nil, expectedHost: String? = nil) async throws -> CodeDiffResponse {
        let host = expectedHost ?? pairedHostKey
        try Task.checkCancellation()
        guard host == pairedHostKey else { throw T3CodeError.disconnected }
        try await ensureConnected()
        try Task.checkCancellation()
        guard host == pairedHostKey, activeHostKey == host else { throw T3CodeError.disconnected }
        let row = threadRow(sessionId)
        let branch = row?.t3String("branch")
        let projectId = row?.t3String("projectId") ?? ""
        let cwd = row?.t3String("worktreePath")
            ?? projectsById[projectId]?.t3String("workspaceRoot")
            ?? threadStreams[sessionId]?.projection?.field("thread")?.t3String("worktreePath")
            ?? ""
        guard !cwd.isEmpty else {
            return CodeDiffResponse(
                isGitRepo: false,
                branch: branch,
                totalAdded: 0,
                totalRemoved: 0,
                files: [],
                selectedPath: nil,
                diffText: ""
            )
        }
        do {
            let result = try await call(
                "review.getDiffPreview",
                payload: .object([
                    "cwd": .string(cwd),
                ])
            )
            return T3Mapping.reviewDiffResponse(branch: branch, value: result, path: path)
        } catch {
            let detail = error.localizedDescription.lowercased()
            if detail.contains("not a git repository")
                || detail.contains("no git repository")
                || detail.contains("not_a_repo") {
                return CodeDiffResponse(
                    isGitRepo: false,
                    branch: branch,
                    totalAdded: 0,
                    totalRemoved: 0,
                    files: [],
                    selectedPath: nil,
                    diffText: ""
                )
            }
            throw error
        }
    }

    // MARK: - VCS / Git Controls (T3 Parity)

    func fetchVcsStatus(cwd: String, localOnly: Bool = false) async throws -> T3VcsStatus {
        try await ensureConnected()
        let result = try await call(
            "vcs.refreshStatus",
            payload: .object([
                "cwd": .string(cwd),
                "localOnly": .bool(localOnly),
            ]),
            timeoutSeconds: localOnly ? 10 : 20
        )
        let isRepo = result.t3Bool("isRepo") ?? false
        let tree = result.field("workingTree")
        let files = tree?.field("files")?.arrayValue ?? []
        let fileCount = tree?.t3Int("fileCount") ?? files.count
        let insertions = tree?.t3Int("insertions") ?? 0
        let deletions = tree?.t3Int("deletions") ?? 0
        var pr: T3VcsPullRequest?
        if let prObj = result.field("pr"),
           let number = prObj.t3Int("number"),
           let url = prObj.t3String("url") {
            pr = T3VcsPullRequest(
                number: number,
                title: prObj.t3String("title") ?? "PR #\(number)",
                url: url,
                baseRef: prObj.t3String("baseRef") ?? "",
                headRef: prObj.t3String("headRef") ?? "",
                state: prObj.t3String("state") ?? "open",
                isDraft: prObj.t3Bool("isDraft") ?? false
            )
        }
        return T3VcsStatus(
            isRepo: isRepo,
            refName: result.t3String("refName"),
            isDefaultRef: result.t3Bool("isDefaultRef") ?? false,
            hasPrimaryRemote: result.t3Bool("hasPrimaryRemote") ?? false,
            hasWorkingTreeChanges: result.t3Bool("hasWorkingTreeChanges") ?? (fileCount > 0),
            changedFileCount: fileCount,
            insertions: insertions,
            deletions: deletions,
            hasUpstream: result.t3Bool("hasUpstream") ?? false,
            aheadCount: result.t3Int("aheadCount") ?? 0,
            behindCount: result.t3Int("behindCount") ?? 0,
            aheadOfDefaultCount: result.t3Int("aheadOfDefaultCount"),
            pr: pr
        )
    }

    func listVcsRefs(cwd: String, query: String? = nil, refresh: Bool = false) async throws -> [T3VcsRef] {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "cwd": .string(cwd),
            "limit": .int(100),
            "refresh": .bool(refresh),
        ]
        if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            payload["query"] = .string(q)
        }
        let result = try await call("vcs.listRefs", payload: .object(payload), timeoutSeconds: 15)
        let rawRefs = result.field("refs")?.arrayValue ?? []
        return rawRefs.compactMap { item -> T3VcsRef? in
            guard let name = item.t3String("name"), !name.isEmpty else { return nil }
            return T3VcsRef(
                name: name,
                isRemote: item.t3Bool("isRemote") ?? false,
                remoteName: item.t3String("remoteName"),
                upstreamRef: item.t3String("upstreamRef"),
                current: item.t3Bool("current") ?? false,
                isDefault: item.t3Bool("isDefault") ?? false,
                worktreePath: item.t3String("worktreePath")
            )
        }
    }

    func switchVcsRef(cwd: String, refName: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "vcs.switchRef",
            payload: .object(["cwd": .string(cwd), "refName": .string(refName)]),
            timeoutSeconds: 20
        )
    }

    func createVcsRef(cwd: String, refName: String, switchRef: Bool = true) async throws {
        try await ensureConnected()
        _ = try await call(
            "vcs.createRef",
            payload: .object([
                "cwd": .string(cwd),
                "refName": .string(refName),
                "switchRef": .bool(switchRef),
            ]),
            timeoutSeconds: 20
        )
    }

    func createVcsWorktree(cwd: String, refName: String, newRefName: String? = nil) async throws -> String {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "cwd": .string(cwd),
            "refName": .string(refName),
            "path": .null,
        ]
        if let newRef = newRefName?.trimmingCharacters(in: .whitespacesAndNewlines), !newRef.isEmpty {
            payload["newRefName"] = .string(newRef)
        }
        let result = try await call("vcs.createWorktree", payload: .object(payload), timeoutSeconds: 30)
        return result.field("worktree")?.t3String("path") ?? ""
    }

    func pullVcs(cwd: String) async throws {
        try await ensureConnected()
        _ = try await call("vcs.pull", payload: .object(["cwd": .string(cwd)]), timeoutSeconds: 30)
    }

    func runGitStackedAction(
        cwd: String,
        action: T3GitStackedAction,
        commitMessage: String? = nil,
        expectedBranch: String? = nil,
        threadId: String? = nil,
        projectId: String? = nil,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> T3GitActionOutcome {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        var payload: [String: CodeJSONValue] = [
            "actionId": .string(UUID().uuidString),
            "cwd": .string(cwd),
            "action": .string(action.rawValue),
        ]
        if let msg = commitMessage?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
            payload["commitMessage"] = .string(msg)
        }
        if let branch = expectedBranch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            payload["expectedBranch"] = .string(branch)
        }
        if let threadId, !threadId.isEmpty {
            payload["threadId"] = .string(threadId)
        }
        if let projectId, !projectId.isEmpty {
            payload["projectId"] = .string(projectId)
        }

        let stream = await client.subscribe("git.runStackedAction", payload: .object(payload))
        var finalSummary = "\(action.displayName)完成"
        var finalPrURL: String?

        for try await event in stream {
            let kind = event.t3String("kind") ?? ""
            switch kind {
            case "phase_started":
                if let label = event.t3String("label"), !label.isEmpty {
                    onProgress(label)
                }
            case "hook_started":
                if let hook = event.t3String("hookName"), !hook.isEmpty {
                    onProgress("正在运行 Hook：\(hook)…")
                }
            case "action_finished":
                if let resultObj = event.field("result") {
                    if let pr = resultObj.field("pr"), let url = pr.t3String("url") {
                        finalPrURL = url
                    }
                    if let toast = resultObj.field("toast"), let title = toast.t3String("title"), !title.isEmpty {
                        finalSummary = title
                    }
                }
            case "action_failed":
                let message = event.t3String("message")
                    ?? event.field("error")?.t3String("message")
                    ?? "\(action.displayName)失败"
                throw T3ClientError.serverFailure(message)
            default:
                break
            }
        }
        return T3GitActionOutcome(summary: finalSummary, prURL: finalPrURL)
    }

    func resolveAndLinkPullRequest(cwd: String, threadId: String, reference: String) async throws -> T3VcsPullRequest {
        try await ensureConnected()
        let cleanedRef = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedRef.isEmpty else { throw T3CodeError.invalidResponse }
        let resolved = try await call(
            "git.resolvePullRequest",
            payload: .object([
                "cwd": .string(cwd),
                "reference": .string(cleanedRef),
            ]),
            timeoutSeconds: 20
        )
        guard let prObj = resolved.field("pullRequest"),
              let number = prObj.t3Int("number"),
              let urlString = prObj.t3String("url"),
              let parsedURL = URL(string: urlString),
              let host = parsedURL.host, !host.isEmpty else {
            throw T3ClientError.serverFailure("无法解析该 Pull Request")
        }
        // Extract owner/repo from path like /owner/repo/pull/123
        let parts = parsedURL.pathComponents.filter { $0 != "/" }
        let repository: String
        if parts.count >= 2 {
            repository = "\(parts[0])/\(parts[1])"
        } else {
            throw T3ClientError.serverFailure("无法从 PR 链接识别仓库名")
        }
        let repoWebUrl = "\(parsedURL.scheme ?? "https")://\(host)/\(repository)"
        let command: [String: CodeJSONValue] = [
            "type": .string("thread.pull-request.link"),
            "commandId": .string(UUID().uuidString),
            "threadId": .string(threadId),
            "host": .string(host),
            "repository": .string(repository),
            "number": .int(number),
            "url": .string(urlString),
            "source": .string("manual"),
            "repositoryWebUrl": .string(repoWebUrl),
        ]
        _ = try await call("orchestration.dispatchCommand", payload: .object(command), timeoutSeconds: 15)
        return T3VcsPullRequest(
            number: number,
            title: prObj.t3String("title") ?? "PR #\(number)",
            url: urlString,
            baseRef: prObj.t3String("baseBranch") ?? prObj.t3String("baseRef") ?? "",
            headRef: prObj.t3String("headBranch") ?? prObj.t3String("headRef") ?? "",
            state: prObj.t3String("state") ?? "open",
            isDraft: prObj.t3Bool("isDraft") ?? false
        )
    }

    nonisolated func streamEvents(sessionId: String, afterSeq: Int) -> AsyncThrowingStream<CodeSSEEvent, Error> {
        let (stream, continuation) = AsyncThrowingStream<CodeSSEEvent, Error>.makeStream()
        let token = UUID()
        let attachment = Task {
            await self.attach(sessionId: sessionId, token: token, afterSeq: afterSeq, continuation: continuation)
        }
        continuation.onTermination = { [weak self] _ in
            attachment.cancel()
            Task { await self?.detach(sessionId: sessionId, token: token) }
        }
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
            try Task.checkCancellation()
            let hadExistingStream = threadStreams[sessionId]?.hasSnapshot == true
            try await ensureThread(sessionId)
            guard var state = threadStreams[sessionId] else { throw T3CodeError.disconnected }
            try Task.checkCancellation()
            state.consumers[token] = continuation
            // 预热快照可能先于页面到达，旧连接的本地序号不能用来跳过新快照。
            let needsCatchUp = state.needsInitialSync || !hadExistingStream || state.emitSequence > afterSeq
            state.needsInitialSync = false
            if needsCatchUp {
                state.emitSequence += 1
                let event = CodeSSEEvent(
                    seq: state.emitSequence,
                    type: "timeline_sync",
                    sessionId: sessionId,
                    sourceClient: "t3",
                    timestamp: Date().ISO8601Format(),
                    data: nil,
                    timelineSnapshot: timelineSnapshot(threadId: sessionId, state: state)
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
        guard state.consumers.removeValue(forKey: token) != nil else { return }
        if state.consumers.isEmpty && (threadWaiters[sessionId]?.isEmpty ?? true) {
            state.task?.cancel()
            cancelHistoryDownloads(subscription: state.subscription)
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
        title: String?,
        modelOptions: [String: CodeJSONValue]? = nil,
        interactionMode: String? = nil
    ) async throws -> CodeSessionDetailResponse {
        try await ensureConnected()
        try await requireCurrentModelConfiguration()
        let projectId = try await resolveProject(cwd: cwd)
        guard let catalog, catalog.readyEngines(T3Mapping.engines(config: config), project: projectId)
            .contains(where: { $0.engine == engine }) else { throw T3CodeError.modelUnavailable }
        let preferred = catalog.selection(for: projectId)
        let selection: (instanceId: String, json: CodeJSONValue)
        if model == nil, thinkingLevel == nil, (modelOptions?.isEmpty ?? true), let preferred,
           preferred.t3String("instanceId") == engine {
            // 复用项目或全局默认设置，包括它指定的思考强度和速度。
            selection = (engine, preferred)
        } else {
            selection = try modelSelection(
                engine: engine, model: model, thinkingLevel: thinkingLevel,
                existing: preferred, projectId: projectId, optionUpdates: modelOptions
            )
        }
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // T3 仅将 "New thread" 识别为占位标题；传中文占位会导致首条消息跳过自动命名。
        let resolvedTitle = trimmedTitle.isEmpty ? "New thread" : trimmedTitle
        let result = try await call(
            "orchestration.launchThread",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "creationSource": .string("mobile"),
                "projectId": .string(projectId),
                "title": .string(resolvedTitle),
                "generateTitle": .bool(trimmedTitle.isEmpty),
                "modelSelection": selection.json,
                "runtimeMode": .string(defaultRuntimeMode(provider: selection.instanceId, projectId: projectId)),
                "interactionMode": .string(interactionMode ?? "default"),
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
        // This local insertion is not tied to the stream cursor. Do not replay it.
        shellBaselineIsAuthoritative = false
        projectsById[projectId] = .object([
            "id": .string(projectId),
            "title": .string(title),
            "workspaceRoot": .string(root),
            "updatedAt": .string(ISO8601DateFormatter().string(from: Date())),
        ])
        return projectId
    }

    /// 选中附件后立即上传到 T3，返回 attachmentId 与字节数；发送消息时直接复用，避免发消息卡在上传。
    private var pairedHostKey: String {
        T3Settings.environmentId.isEmpty ? T3Settings.baseURLText : T3Settings.environmentId
    }

    func uploadAttachment(_ attachment: CodeAttachmentUpload, expectedHost: String? = nil,
                          progress: @escaping @Sendable (Int) -> Void = { _ in }) async throws -> (attachmentId: String, sizeBytes: Int) {
        let host = expectedHost ?? pairedHostKey
        try await ensureConnected()
        guard pairedHostKey == host, activeHostKey == host, let baseURL = activeBaseURL else {
            throw T3CodeError.disconnected
        }
        let uploaded = try await upload(attachment, baseURL: baseURL, expectedHost: host, progress: progress)
        // 上传已得到同一主机确认，WebSocket 重连不应丢弃回执。
        guard pairedHostKey == host else { throw T3CodeError.disconnected }
        guard let attachmentId = uploaded.t3String("id") else { throw T3CodeError.invalidResponse }
        let localSize = attachment.localFileURL.flatMap { try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        let sizeBytes = uploaded.t3Int("sizeBytes") ?? localSize ?? Data(base64Encoded: attachment.dataBase64)?.count ?? 0
        return (attachmentId, sizeBytes)
    }

    func sendMessage(_ entry: CodePendingSubmission, expectedHost: String) async throws {
        try await ensureConnected()
        guard pairedHostKey == expectedHost, !Task.isCancelled else { throw T3CodeError.disconnected }
        guard let payload = T3MessageSubmission.payload(for: entry) else { throw T3CodeError.invalidResponse }
        _ = try await call("orchestration.dispatchCommand", payload: payload)
    }

    private func resolveRelativeURL(_ relative: String, baseURL: URL) throws -> URL {
        // These routes receive the paired environment's bearer token. Do not
        // forward it to URLs with a different origin returned in an RPC result.
        guard let resolved = URL(string: relative, relativeTo: baseURL)?.absoluteURL,
              let origin = URLComponents(url: resolved, resolvingAgainstBaseURL: false),
              let expected = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              origin.user == nil, origin.password == nil,
              origin.scheme?.lowercased() == expected.scheme?.lowercased(),
              origin.host?.lowercased() == expected.host?.lowercased(),
              (origin.port ?? (origin.scheme == "https" ? 443 : 80)) ==
                (expected.port ?? (expected.scheme == "https" ? 443 : 80)) else {
            throw T3CodeError.invalidResponse
        }
        return resolved
    }

    private func upload(_ attachment: CodeAttachmentUpload, baseURL: URL, expectedHost: String,
                        progress: @escaping @Sendable (Int) -> Void) async throws -> CodeJSONValue {
        let data: Data?
        let size: Int
        if let file = attachment.localFileURL {
            size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            data = nil
        } else {
            data = Data(base64Encoded: attachment.dataBase64)
            size = data?.count ?? 0
        }
        guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let isImage = attachment.kind == "image"
        let result = try await call(
            "attachments.createUploadUrl",
            payload: .object([
                "type": .string(isImage ? "image" : "file"),
                "name": .string(attachment.name),
                "mimeType": .string(attachment.mimeType),
                "sizeBytes": .int(size),
            ])
        )
        guard pairedHostKey == expectedHost, activeBaseURL == baseURL, !Task.isCancelled else {
            throw T3CodeError.disconnected
        }
        guard let attachmentId = result.t3String("attachmentId"),
              let relativeURL = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        var request = URLRequest(url: try resolveRelativeURL(relativeURL, baseURL: baseURL))
        request.httpMethod = "POST"
        request.setValue(attachment.mimeType, forHTTPHeaderField: "Content-Type")
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let delegate = T3UploadProgress(progress)
        let response: URLResponse
        if let file = attachment.localFileURL {
            (_, response) = try await uploadSession.upload(for: request, fromFile: file, delegate: delegate)
        } else if let data {
            (_, response) = try await uploadSession.upload(for: request, from: data, delegate: delegate)
        } else {
            throw T3CodeError.invalidResponse
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let detail = code == 413 ? "上传通道限制了附件大小，请压缩后重试" : "附件上传失败（HTTP \(code)）"
            throw T3CodeError.httpStatus(code, detail)
        }
        return .object([
            "type": .string(isImage ? "image" : "file"),
            "id": .string(attachmentId),
            "name": .string(attachment.name),
            "mimeType": .string(attachment.mimeType),
            "sizeBytes": .int(size),
        ])
    }

    // MARK: - 定时任务

    func scheduledTaskStream() async throws -> AsyncThrowingStream<CodeJSONValue, Error> {
        try await ensureConnected()
        guard let client else { throw T3CodeError.disconnected }
        return await client.subscribe("scheduledTasks.subscribe")
    }

    private func readCurrentScheduledTasks() async throws -> [CodeJSONValue] {
        guard let source = client, activeHostKey == pairedHostKey else { throw T3CodeError.disconnected }
        let subscription = await source.subscription("scheduledTasks.subscribe", payload: .object([:]))
        do {
            let result = try await withThrowingTaskGroup(of: [CodeJSONValue].self) { group in
                group.addTask {
                    for try await value in subscription.stream {
                        if let tasks = value.field("tasks")?.arrayValue { return tasks }
                    }
                    throw T3CodeError.disconnected
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(4))
                    throw T3CodeError.timeout
                }
                defer { group.cancelAll() }
                guard let result = try await group.next() else { throw T3CodeError.disconnected }
                return result
            }
            await source.cancelSubscription(subscription)
            guard source === client, activeHostKey == pairedHostKey else { throw T3CodeError.disconnected }
            return result
        } catch {
            await source.cancelSubscription(subscription)
            throw error
        }
    }

    func saveScheduledTask(original: CodeScheduledTask?, title: String, prompt: String,
                           projectID: String, schedule: CodeJSONValue) async throws {
        try await ensureConnected()
        guard let schedule = T3ScheduledTaskEdit.schedule(schedule) else { throw T3CodeError.invalidResponse }
        let host = pairedHostKey
        let clientAtStart = client
        let commandID = UUID().uuidString
        if let original {
            let tasks = try await readCurrentScheduledTasks()
            let latest = tasks.first { $0.t3String("id") == original.id }
            guard let latest,
                  let payload = T3ScheduledTaskEdit.editPayload(
                    original: original, latest: latest, title: title, prompt: prompt, projectID: projectID,
                    requested: schedule, commandID: commandID
                  ) else { throw T3CodeError.scheduledTaskChanged }
            guard host == pairedHostKey, clientAtStart === client else { throw T3CodeError.disconnected }
            _ = try await call("scheduledTasks.upsert", payload: payload)
            return
        }

        try await requireCurrentModelConfiguration()
        guard let catalog, projectsById[projectID] != nil else { throw T3CodeError.invalidResponse }
        let ready = catalog.readyEngines(T3Mapping.engines(config: config), project: projectID)
        let preferred = catalog.selection(for: projectID)
        let selection: CodeJSONValue
        let selectedProvider: String
        if let preferred, let id = preferred.t3String("instanceId"), ready.contains(where: { $0.engine == id }) {
            selection = preferred
            selectedProvider = id
        } else {
            guard let engine = ready.first(where: { catalog.preferred($0.engine) != nil })?.engine else {
                throw T3CodeError.modelUnavailable
            }
            selection = try modelSelection(engine: engine, model: nil, thinkingLevel: nil, projectId: projectID).json
            selectedProvider = engine
        }
        // The existing editor promises that a new task requires approval.
        let supported = config?.t3Array("providers")
            .first { $0.t3String("instanceId") == selectedProvider }?.field("supportedRuntimeModes")?.arrayValue
        if let supported, !supported.contains(.string("approval-required")) {
            throw T3CodeError.scheduledTaskApprovalUnavailable
        }
        guard clientAtStart === client, host == pairedHostKey else { throw T3CodeError.disconnected }
        _ = try await call("scheduledTasks.upsert", payload: .object([
            "commandId": .string(commandID), "title": .string(title), "prompt": .string(prompt),
            "schedule": schedule, "enabled": .bool(true), "projectId": .string(projectID),
            "creationSource": .string("mobile"), "modelSelection": selection,
            "workspaceStrategy": .object(["type": .string("root")]),
            "runtimeMode": .string("approval-required"), "interactionMode": .string("default"),
        ]))
    }

    func setScheduledTask(id: String, enabled: Bool) async throws {
        try await ensureConnected()
        _ = try await call("scheduledTasks.setEnabled", payload: .object([
            "id": .string(id),
            "enabled": .bool(enabled),
        ]))
    }

    func deleteScheduledTask(id: String) async throws {
        try await ensureConnected()
        _ = try await call("scheduledTasks.delete", payload: .object(["id": .string(id)]))
    }

    func runScheduledTaskNow(id: String) async throws {
        try await ensureConnected()
        _ = try await call("scheduledTasks.runNow", payload: .object(["id": .string(id)]))
    }

    /// 取项目 favicon：先 `assets.createUrl` 换成签名 URL，再带 token 下载原图。
    func projectFaviconData(workspaceRoot: String, faviconPath: String?) async throws -> Data {
        try await ensureConnected()
        let host = pairedHostKey
        guard let source = client, let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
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
        guard source === client, pairedHostKey == host, activeBaseURL == baseURL else { throw T3CodeError.disconnected }
        guard let relative = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        var request = URLRequest(url: try resolveRelativeURL(relative, baseURL: baseURL))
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
    func attachmentData(
        attachmentId: String,
        fileName: String? = nil,
        mimeType: String? = nil,
        disposition: String? = nil,
        onProgress: (@Sendable (FileDownloadProgress) -> Void)? = nil
    ) async throws -> Data {
        try await ensureConnected()
        let host = pairedHostKey
        guard let source = client, let baseURL = activeBaseURL else { throw T3CodeError.disconnected }
        var resource: [String: CodeJSONValue] = [
            "_tag": .string("attachment"),
            "attachmentId": .string(attachmentId),
        ]
        if let fileName, !fileName.isEmpty { resource["fileName"] = .string(fileName) }
        if let mimeType, !mimeType.isEmpty { resource["mimeType"] = .string(mimeType) }
        if let disposition, !disposition.isEmpty { resource["disposition"] = .string(disposition) }
        let result = try await call(
            "assets.createUrl",
            payload: .object([
                "resource": .object(resource),
            ])
        )
        guard source === client, pairedHostKey == host, activeBaseURL == baseURL else { throw T3CodeError.disconnected }
        guard let relative = result.t3String("relativeUrl") else { throw T3CodeError.invalidResponse }
        var request = URLRequest(url: try resolveRelativeURL(relative, baseURL: baseURL))
        if let token = try? T3Settings.token() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await StreamingHTTPDownloader.shared.fetch(
            request: request,
            onProgress: onProgress
        )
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
            let host = pairedHostKey
            let (id, _) = try await uploadAttachment(testUpload, expectedHost: host)
            guard activeHostKey == host, pairedHostKey == host else { throw T3CodeError.disconnected }
            let data = try await attachmentData(attachmentId: id)
            print("tokenboard.attach.ok bytes=\(data.count) id=\(id)")
            if activeHostKey == host, pairedHostKey == host {
                _ = try? await call("attachments.delete", payload: .object(["attachmentId": .string(id)]))
            }
        } catch {
            print("tokenboard.attach.fail \(error)")
        }
    }
    #endif

    private func activeRunId(for sessionId: String) -> String? {
        if let active = threadRow(sessionId)?.t3String("activeRunId"), !active.isEmpty {
            return active
        }
        let activeRunStatuses: Set<String> = ["preparing", "starting", "running", "waiting"]
        return threadStreams[sessionId]?.runs.values
            .filter { activeRunStatuses.contains($0.t3String("status") ?? "") }
            .max { ($0.t3Int("ordinal") ?? 0) < ($1.t3Int("ordinal") ?? 0) }?
            .t3String("id")
    }

    func forceStop(sessionId: String) async throws {
        try await ensureConnected()
        var payload: [String: CodeJSONValue] = [
            "threadId": .string(sessionId),
        ]
        // 对齐 T3 dqe schema：仅传入仍在运行的 runId，避免误传已结束的 latestRunId。
        if let runId = activeRunId(for: sessionId) {
            payload["runId"] = .string(runId)
        }
        _ = try await call("orchestration.forceStopThread", payload: .object(payload))
    }

    func abort(sessionId: String) async throws {
        try await ensureConnected()
        // 对齐 T3 Kzt（EnvironmentCommands.interruptThreadTurn）：
        // 有活跃 run 时派发 run.interrupt 并附带 holdQueue: true（防止排队消息立即自动补跑）；否则派发 thread.stop。
        if let runId = activeRunId(for: sessionId) {
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("run.interrupt"),
                    "threadId": .string(sessionId),
                    "runId": .string(runId),
                    "holdQueue": .bool(true),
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
        request: CodeApprovalRequest,
        feedback: String?,
        confirmed: Bool?,
        value: String?,
        cancelled: Bool,
        elicitationContent: [String: CodeJSONValue]? = nil
    ) async throws {
        try await ensureConnected()
        let requestId = request.id
        let context = try currentApproval(threadID: sessionId, requestID: requestId)
        guard context.request == request, request.sessionId == sessionId else { throw T3CodeError.invalidApproval }
        var fields: [String: CodeJSONValue] = [:]
        if context.kind == "user_input", let questionId = context.questionId {
            guard let value else { throw T3CodeError.invalidApproval }
            return try await respondQuestions(sessionId: sessionId, requestId: requestId,
                                             answers: [questionId: [context.answerValues[value] ?? value]])
        }
        let fallback = cancelled ? "cancel" : confirmed.map { $0 ? "accept" : "decline" }
        guard let chosen = fallback ?? value.flatMap({ context.decisions[$0] }),
              context.decisions.values.contains(chosen) else { throw T3CodeError.invalidApproval }
        fields["decision"] = .string(chosen)
        if let elicitationContent, !elicitationContent.isEmpty, chosen == "accept" {
            fields["content"] = .object(elicitationContent)
        }
        if let feedback = feedback?.trimmingCharacters(in: .whitespacesAndNewlines), !feedback.isEmpty {
            guard chosen == "decline", context.supportsFeedback else { throw T3CodeError.approvalFeedbackUnavailable }
            fields["feedback"] = .string(feedback)
        }
        try await submitRuntimeReply(threadID: sessionId, requestID: requestId, type: "runtime-request.respond", fields: fields)
    }

    @discardableResult
    func updateConfig(
        sessionId: String,
        model: String? = nil,
        thinkingLevel: String? = nil,
        modelOptions: [String: CodeJSONValue]? = nil,
        title: String? = nil
    ) async throws -> CodeAppliedThreadConfiguration {
        try await ensureConnected()
        let host = pairedHostKey
        let server = client
        var result = CodeAppliedThreadConfiguration()
        let rawTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var intended: (instanceId: String, json: CodeJSONValue)?
        let hasOptionUpdates = !(modelOptions?.isEmpty ?? true)
        if model != nil || thinkingLevel != nil || hasOptionUpdates {
            try await requireCurrentModelConfiguration()
            // Read only the thread header, not its transcript. A desktop model
            // change can be newer than the shell row queued on this phone.
            let live = try await call("orchestration.getThreadProjection", payload: .object([
                "threadId": .string(sessionId), "fields": .array([])
            ]))
            guard let thread = (live.field("projection") ?? live).field("thread"),
                  thread.t3String("id") == sessionId else { throw T3CodeError.invalidResponse }
            let current = thread.field("modelSelection")
            let engine = current?.t3String("instanceId") ?? thread.t3String("providerInstanceId")
                ?? threadRow(sessionId)?.t3String("providerInstanceId")
            guard let engine else { throw T3CodeError.modelUnavailable }
            intended = try modelSelection(
                engine: engine, model: model ?? current?.t3String("model"), thinkingLevel: thinkingLevel,
                existing: current, projectId: thread.t3String("projectId"), modelIsSlug: model == nil,
                optionUpdates: modelOptions
            )
        }

        guard server === client, host == pairedHostKey else { throw T3CodeError.disconnected }
        if let rawTitle, !rawTitle.isEmpty {
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("thread.metadata.update"),
                    "threadId": .string(sessionId),
                    "title": .string(rawTitle),
                ])
            )
            result.title = rawTitle
        }
        if let intended {
            guard server === client, host == pairedHostKey else { throw T3CodeError.disconnected }
            _ = try await call(
                "orchestration.dispatchCommand",
                payload: .object([
                    "commandId": .string(UUID().uuidString),
                    "type": .string("thread.model-selection.set"),
                    "threadId": .string(sessionId),
                    "modelSelection": intended.json,
                ])
            )
            result.instanceID = intended.instanceId
            result.model = T3Mapping.modelFullId(selection: intended.json)
            let reasoningId = reasoningOptionId(selection: intended.json)
            result.thinkingLevel = T3Mapping.thinkingLevel(selection: intended.json, reasoningOptionId: reasoningId)
            result.modelOptions = T3Mapping.modelOptions(selection: intended.json, reasoningOptionId: reasoningId)
        }
        return result
    }

    /// 让 T3 根据当前会话上下文重新生成标题。
    func regenerateTitle(sessionId: String) async throws {
        try await ensureConnected()
        _ = try await call(
            "orchestration.dispatchCommand",
            payload: .object([
                "commandId": .string(UUID().uuidString),
                "type": .string("thread.metadata.update"),
                "threadId": .string(sessionId),
                "regenerateTitle": .bool(true),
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
            if threadRow(id) != nil { shellBaselineIsAuthoritative = false }
            rows.removeValue(forKey: id)
            archivedRows.removeValue(forKey: id)
        }
    }
}

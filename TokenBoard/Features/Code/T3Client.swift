import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(OSLog)
import OSLog
#endif

protocol T3WebSocket: AnyObject, Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
}

extension URLSessionWebSocketTask: T3WebSocket {}

struct T3EnvironmentDescriptor: Decodable, Sendable {
    let environmentId: String
    let label: String?
    let serverVersion: String
    let orchestrationProtocolVersion: Int?
}

struct T3Credentials: Sendable, Equatable {
    let baseURL: URL
    let accessToken: String
}

enum T3ClientError: LocalizedError, Sendable {
    case invalidURL
    case httpStatus(Int, String)
    case unsupportedProtocol(Int?)
    case notConnected
    case serverFailure(String)
    case connectionClosed
    case invalidFrame

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "连接地址无效，请检查网络配置。"
        case .httpStatus(let code, let detail):
            return Self.sanitizedHTTPMessage(code: code, detail: detail)
        case .unsupportedProtocol(let version):
            return "T3 协议版本不匹配（服务端 \(version.map(String.init) ?? "未知")，需要 2）。"
        case .notConnected:
            return "无法连接 Mac，请确认电脑已开机并保持网络畅通。"
        case .serverFailure(let detail):
            let clean = Self.sanitizeText(detail)
            return clean.isEmpty ? "服务暂时无法处理请求，请稍后重试。" : "服务返回异常：\(clean)"
        case .connectionClosed:
            return "与 Mac 的连接已断开，请确认电脑在线后重试。"
        case .invalidFrame:
            return "T3 的响应不完整或太大，正在重连。"
        }
    }

    static func sanitizedHTTPMessage(code: Int, detail: String) -> String {
        if code == 401 || code == 403 {
            return "鉴权已失效，请重新配对。"
        }
        if (502...530).contains(code) || code == 0 {
            return "无法连接 Mac，请确认电脑已开机并保持网络畅通。"
        }
        let clean = sanitizeText(detail)
        if !clean.isEmpty {
            return clean
        }
        return "暂时无法连接，请稍后重试。"
    }

    static func sanitizeText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        let htmlSignals = ["<!doctype", "<html", "<head", "<body", "<title", "<script", "cloudflare tunnel", "error code 5"]
        if htmlSignals.contains(where: { lower.contains($0) }) {
            return ""
        }
        if trimmed.count > 140 || trimmed.contains("\n") {
            return ""
        }
        return trimmed
    }
}

private struct RPCRequest: Encodable {
    let id: Int
    let method: String
    let payload: CodeJSONValue
    let kind = "Request"
    /// T3 rejects anything but an array here, including a missing field.
    let headers: [String] = []

    enum CodingKeys: String, CodingKey {
        case id
        case method = "tag"
        case payload
        case kind = "_tag"
        case headers
    }
}

/// Effect peers can encode request IDs as JSON numbers or decimal strings.
private enum RPCRequestID: Codable {
    case number(Int)
    case text(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) { self = .number(number) }
        else { self = .text(try container.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let number): try container.encode(number)
        case .text(let text): try container.encode(text)
        }
    }

    var integer: Int? {
        switch self {
        case .number(let number): number
        case .text(let text): Int(text)
        }
    }
}

private struct RPCAck: Encodable {
    let _tag = "Ack"
    let requestId: RPCRequestID
}

private struct RPCFrame: Decodable {
    let kind: String
    let requestId: RPCRequestID?
    let values: [CodeJSONValue]?
    let exit: RPCExit?

    enum CodingKeys: String, CodingKey {
        case kind = "_tag"
        case requestId
        case values
        case exit
    }
}

private struct RPCExit: Decodable {
    let kind: String
    let value: CodeJSONValue?
    let cause: [CodeJSONValue]?

    enum CodingKeys: String, CodingKey {
        case kind = "_tag"
        case value
        case cause
    }
}

struct T3PairingResult: Sendable {
    let token: String
    let scopes: [String]
}

/// T3 RPC's default 5/15/5-second heartbeat on the monotonic clock. Keeping the
/// decision separate makes slow scheduling and inbound progress testable without sleeps.
struct T3HeartbeatState {
    enum Decision: Equatable {
        case sleep(until: ContinuousClock.Instant)
        case ping
        case close
    }

    private static let interval = Duration.seconds(5)
    private static let timeout = Duration.seconds(15)
    private static let minimumGrace = Duration.seconds(5)
    private var firstPingAt: ContinuousClock.Instant?
    private var lastPingAt: ContinuousClock.Instant?

    mutating func decide(now: ContinuousClock.Instant, lastActivity: ContinuousClock.Instant) -> Decision {
        if let first = firstPingAt, lastActivity > first {
            firstPingAt = nil
            lastPingAt = nil
        }
        if let first = firstPingAt {
            let deadline = max(lastActivity + Self.timeout, first + Self.minimumGrace)
            if now >= deadline { return .close }
            let nextPing = (lastPingAt ?? first) + Self.interval
            if now >= nextPing {
                lastPingAt = now
                return .ping
            }
            return .sleep(until: min(deadline, nextPing))
        }

        let nextPing = lastActivity + Self.interval
        guard now >= nextPing else { return .sleep(until: nextPing) }
        firstPingAt = now
        lastPingAt = now
        return .ping
    }
}

actor T3Client {
    #if canImport(OSLog)
    private static let timingLog = Logger(subsystem: "TokenBoard", category: "T3Performance")

    #endif

    nonisolated static func logTiming(_ stage: String, since start: ContinuousClock.Instant) {
        #if canImport(OSLog)
        let elapsed = start.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        timingLog.debug("\(stage, privacy: .public)耗时 \(milliseconds, privacy: .public) 毫秒")
        #endif
    }

    static let protocolVersion = 2

    private let credentials: T3Credentials
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let makeSocket: @Sendable (URL) -> any T3WebSocket
    private var socket: (any T3WebSocket)?
    private var frameBuffer = Data()
    private static let frameByteLimit = 32 * 1024 * 1024
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var nextRequestId = 1
    private var probeID: UUID?
    private var probeTimer: Task<Void, Never>?
    private var probeSend: Task<Void, Never>?
    private var lastActivity = ContinuousClock.now
    private var probeStarted: ContinuousClock.Instant?
    private var estimatedRTT: TimeInterval = 0.35
    private var unary: [Int: CheckedContinuation<CodeJSONValue, Error>] = [:]
    private var streams: [Int: AsyncThrowingStream<CodeJSONValue, Error>.Continuation] = [:]
    private var activityWaiters: [CheckedContinuation<Bool, Never>] = []

    /// socket 意外死亡时的回调（主动 disconnect 不触发）——让上层立刻把状态点改成「重连中」，
    /// 而不是等下一次请求超时才发现。
    private var dropHandler: (@Sendable () -> Void)?

    private static let formURLEncodedAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    init(credentials: T3Credentials, session: URLSession = .shared,
         makeSocket: (@Sendable (URL) -> any T3WebSocket)? = nil) {
        self.credentials = credentials
        self.session = session
        self.makeSocket = makeSocket ?? { url in
            let task = session.webSocketTask(with: url)
            task.maximumMessageSize = Self.frameByteLimit
            return task
        }
    }

    func onUnexpectedDrop(_ handler: @escaping @Sendable () -> Void) {
        dropHandler = handler
    }

    // MARK: - HTTP

    static func fetchDescriptor(
        baseURL: URL,
        session: URLSession = .shared
    ) async throws -> T3EnvironmentDescriptor {
        let url = baseURL.appendingPathComponent(".well-known/t3/environment")
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3ClientError.httpStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
        return try JSONDecoder().decode(T3EnvironmentDescriptor.self, from: data)
    }

    static func exchangePairingCode(
        baseURL: URL,
        code: String,
        label: String = "TokenBoard",
        session: URLSession = .shared
    ) async throws -> T3PairingResult {
        var request = URLRequest(url: baseURL.appendingPathComponent("oauth/token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = [
            "grant_type": "urn:ietf:params:oauth:grant-type:token-exchange",
            "subject_token": code,
            "subject_token_type": "urn:t3:params:oauth:token-type:environment-bootstrap",
            "requested_token_type": "urn:ietf:params:oauth:token-type:access_token",
            "client_label": label,
            "client_device_type": "mobile",
            "client_os": "iOS",
        ]
        request.httpBody = form
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: Self.formURLEncodedAllowed) ?? "")" }
            .joined(separator: "&")
            .data(using: .utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3ClientError.httpStatus(
                (response as? HTTPURLResponse)?.statusCode ?? 0,
                String(data: data, encoding: .utf8) ?? ""
            )
        }
        struct ScopeValue: Decodable {
            let values: [String]

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let text = try? container.decode(String.self) {
                    values = text.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
                } else if let list = try? container.decode([String].self) {
                    values = list
                } else {
                    values = []
                }
            }
        }
        struct TokenResponse: Decodable {
            let access_token: String
            let scope: ScopeValue?
        }
        let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
        return T3PairingResult(token: decoded.access_token, scopes: decoded.scope?.values ?? [])
    }

    static func fetchWebSocketTicket(
        baseURL: URL,
        accessToken: String,
        session: URLSession = .shared,
        timeoutInterval: TimeInterval? = 4.0
    ) async throws -> String {
        var request = URLRequest(url: baseURL.appendingPathComponent("api/auth/websocket-ticket/rpc"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let timeoutInterval {
            request.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw T3ClientError.httpStatus(
                (response as? HTTPURLResponse)?.statusCode ?? 0,
                String(data: data, encoding: .utf8) ?? ""
            )
        }
        struct TicketResponse: Decodable { let ticket: String }
        return try JSONDecoder().decode(TicketResponse.self, from: data).ticket
    }

    // MARK: - Socket

    func connect(skipDescriptorCheck: Bool = false, preFetchedTicket: String? = nil) async throws {
        if socket != nil { return }
        if !skipDescriptorCheck {
            let descriptor = try await Self.fetchDescriptor(baseURL: credentials.baseURL, session: session)
            guard descriptor.orchestrationProtocolVersion == Self.protocolVersion else {
                throw T3ClientError.unsupportedProtocol(descriptor.orchestrationProtocolVersion)
            }
        }
        let ticket: String
        if let preFetchedTicket, !preFetchedTicket.isEmpty {
            ticket = preFetchedTicket
        } else {
            ticket = try await Self.fetchWebSocketTicket(
                baseURL: credentials.baseURL,
                accessToken: credentials.accessToken,
                session: session
            )
        }

        guard var components = URLComponents(url: credentials.baseURL, resolvingAgainstBaseURL: false) else {
            throw T3ClientError.invalidURL
        }
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        let prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = prefix.isEmpty ? "/ws" : "/\(prefix)/ws"
        components.queryItems = [
            URLQueryItem(name: "wsTicket", value: ticket),
            URLQueryItem(name: "orchestrationProtocol", value: String(Self.protocolVersion)),
            URLQueryItem(name: "clientCapabilities", value: "settingsSecretReferences"),
            URLQueryItem(name: "clientSurface", value: "mobile"),
            URLQueryItem(name: "clientAppVersion", value: "1.0"),
            URLQueryItem(name: "clientDeviceType", value: "mobile"),
            URLQueryItem(name: "clientOs", value: "iOS"),
            URLQueryItem(name: "connectionMethod", value: "direct"),
            // T3 v2 peers that support this send large frames in 48 KiB parts.
            // Older peers ignore the query parameter and send ordinary frames.
            URLQueryItem(name: "frameParts", value: "1"),
        ]
        guard let url = components.url else { throw T3ClientError.invalidURL }

        try Task.checkCancellation()
        let task = makeSocket(url)
        let start = ContinuousClock.now
        socket = task
        lastActivity = .now
        task.resume()
        receiveTask = Task { [weak self] in await self?.receiveLoop(on: task, start: start) }
    }

    func probeConnection(timeoutSeconds: TimeInterval = 2.0) async -> Bool {
        guard let currentSocket = socket else { return false }
        // 先登记再发送，让超时覆盖卡住的发送。前台唤醒和网络切换共用一次探活。
        return await withCheckedContinuation { continuation in
            activityWaiters.append(continuation)
            guard probeID == nil else { return }
            let id = UUID()
            probeID = id
            probeStarted = .now
            let deadline = max(timeoutSeconds, min(6.0, estimatedRTT * 4))
            probeTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(deadline)) }
                catch { return }
                await self?.failProbe(id)
            }
            probeSend = Task { [weak self] in
                guard !Task.isCancelled else { return }
                do { try await currentSocket.send(.string(#"{"_tag":"Ping"}"#)) }
                catch { await self?.failProbe(id) }
            }
        }
    }

    private func failProbe(_ id: UUID) {
        guard probeID == id else { return }
        resolveActivityWaiters(alive: false)
    }

    private func resolveActivityWaiters(alive: Bool) {
        guard !activityWaiters.isEmpty else { return }
        if alive, let probeStarted {
            let elapsed = probeStarted.duration(to: .now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            estimatedRTT = 0.7 * estimatedRTT + 0.3 * min(seconds, 6.0)
        }
        probeStarted = nil
        probeID = nil
        probeTimer?.cancel()
        probeTimer = nil
        probeSend?.cancel()
        probeSend = nil
        let waiters = activityWaiters
        activityWaiters.removeAll()
        for waiter in waiters { waiter.resume(returning: alive) }
    }

    func disconnect() {
        closeTransport(with: .goingAway, error: T3ClientError.connectionClosed)
    }

    private func closeTransport(with code: URLSessionWebSocketTask.CloseCode, error: Error) {
        receiveTask?.cancel()
        pingTask?.cancel()
        receiveTask = nil
        pingTask = nil
        socket?.cancel(with: code, reason: nil)
        socket = nil
        frameBuffer = Data()
        resolveActivityWaiters(alive: false)
        failAll(with: error)
    }

    func call(
        _ method: String,
        payload: CodeJSONValue = .object([:]),
        timeoutSeconds: TimeInterval = 25
    ) async throws -> CodeJSONValue {
        let id = takeRequestId()
        let timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(1, timeoutSeconds) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.timeoutUnary(id: id)
        }
        defer { timeoutTask.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                unary[id] = continuation
                Task {
                    do { try await self.send(id: id, method: method, payload: payload) }
                    catch { self.fail(id: id, error: error) }
                }
            }
        } onCancel: {
            Task { await self.cancelUnary(id: id) }
        }
    }

    func subscribe(
        _ method: String,
        payload: CodeJSONValue = .object([:])
    ) -> AsyncThrowingStream<CodeJSONValue, Error> {
        subscription(method, payload: payload).stream
    }

    struct Subscription: Sendable {
        let id: Int
        let stream: AsyncThrowingStream<CodeJSONValue, Error>
    }

    func cancelSubscription(_ subscription: Subscription) {
        interrupt(id: subscription.id)
    }

    func subscription(_ method: String, payload: CodeJSONValue) -> Subscription {
        let id = takeRequestId()
        let (stream, continuation) = AsyncThrowingStream<CodeJSONValue, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        streams[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.interrupt(id: id) }
        }
        Task {
            do { try await self.send(id: id, method: method, payload: payload) }
            catch { self.finishStream(id: id, error: error) }
        }
        return Subscription(id: id, stream: stream)
    }

    // MARK: - Internals

    private func takeRequestId() -> Int {
        defer { nextRequestId += 1 }
        return nextRequestId
    }

    private func send(id: Int, method: String, payload: CodeJSONValue) async throws {
        guard unary[id] != nil || streams[id] != nil else { return }
        guard let socket else { throw T3ClientError.notConnected }
        let data = try encoder.encode(RPCRequest(id: id, method: method, payload: payload))
        guard let text = String(data: data, encoding: .utf8) else { throw T3ClientError.invalidURL }
        try await socket.send(.string(text))
    }

    private func sendRaw(_ text: String) {
        guard let socket else { return }
        Task { try? await socket.send(.string(text)) }
    }

    private func receiveLoop(on source: any T3WebSocket, start: ContinuousClock.Instant) async {
        var isFirstFrame = true
        while !Task.isCancelled, socket === source {
            do {
                let message = try await source.receive()
                guard !Task.isCancelled, socket === source else { return }
                if isFirstFrame {
                    isFirstFrame = false
                    Self.logTiming("WebSocket 启动至首帧", since: start)
                    // The route's handshake/snapshot deadline owns startup. An
                    // idle heartbeat must not kill a slow socket mid-handshake.
                    pingTask = Task { [weak self] in await self?.pingLoop() }
                }
                switch message {
                case .string(let text): try receiveFrame(Data(text.utf8))
                case .data(let data): try receiveFrame(data)
                @unknown default: break
                }
            } catch {
                guard !Task.isCancelled, socket === source else { return }
                closeTransport(with: .abnormalClosure, error: error)
                reportDrop()
                return
            }
        }
    }

    private func markInboundActivity() {
        lastActivity = .now
        resolveActivityWaiters(alive: true)
    }

    private func receiveFrame(_ data: Data) throws {
        // T3 marks every non-final text part with ASCII record separator (0x1e).
        // Consider parts progress on a slow line, but never acknowledge a partial RPC.
        if data.first == 0x1e {
            guard data.count > 1, data.count - 1 <= Self.frameByteLimit - frameBuffer.count else {
                throw T3ClientError.invalidFrame
            }
            frameBuffer.append(contentsOf: data.dropFirst())
            markInboundActivity()
            return
        }
        if frameBuffer.isEmpty {
            try handle(data)
        } else {
            guard data.count <= Self.frameByteLimit - frameBuffer.count else { throw T3ClientError.invalidFrame }
            frameBuffer.append(data)
            let whole = frameBuffer
            frameBuffer = Data()
            try handle(whole)
        }
    }

    /// 与 T3 客户端（RpcSessionFactory：`pingInterval=5s, pingTimeout=15s`）完全对齐：
    /// 静默 5s 发一次 Ping，期间每 5s 补发；任意入站帧（含 0x1e 分片与服务端 20s 主动 Pong）都会重置窗口，
    /// 只有连续 15s（且距首次 Ping 至少 5s）无任何入站帧才判定断线。
    private func pingLoop() async {
        var heartbeat = T3HeartbeatState()
        while !Task.isCancelled, let current = socket {
            switch heartbeat.decide(now: .now, lastActivity: lastActivity) {
            case .sleep(let wakeAt):
                do { try await Task.sleep(until: wakeAt, clock: .continuous) }
                catch { return }
            case .ping:
                sendRaw(#"{"_tag":"Ping"}"#)
            case .close:
                guard !Task.isCancelled, socket === current else { return }
                disconnect()
                reportDrop()
                return
            }
        }
    }

    private func acknowledge(_ requestId: RPCRequestID) {
        guard let data = try? encoder.encode(RPCAck(requestId: requestId)) else { return }
        sendRaw(String(decoding: data, as: UTF8.self))
    }

    private func handle(_ data: Data) throws {
        guard data.count <= Self.frameByteLimit else { throw T3ClientError.invalidFrame }
        let frame: RPCFrame
        do { frame = try decoder.decode(RPCFrame.self, from: data) }
        catch { throw T3ClientError.invalidFrame }
        markInboundActivity()
        switch frame.kind {
        case "Chunk":
            guard let requestId = frame.requestId, let id = requestId.integer,
                  let continuation = streams[id] else { return }
            for value in frame.values ?? [] {
                switch continuation.yield(value) {
                case .enqueued:
                    break
                case .dropped:
                    // Losing an ordered event invalidates this projection. End
                    // this subscription rather than silently showing a stale thread.
                    finishStream(id: id, error: T3ClientError.invalidFrame)
                    sendRaw(#"{"_tag":"Interrupt","requestId":\#(id),"interruptors":[]}"#)
                    return
                case .terminated:
                    interrupt(id: id)
                    return
                @unknown default:
                    interrupt(id: id)
                    return
                }
            }
            acknowledge(requestId)
        case "Exit":
            guard let id = frame.requestId?.integer else { return }
            if frame.exit?.kind == "Success" {
                unary.removeValue(forKey: id)?.resume(returning: frame.exit?.value ?? .null)
                streams.removeValue(forKey: id)?.finish()
            } else {
                fail(id: id, error: T3ClientError.serverFailure(describe(frame.exit)))
            }
        case "Defect", "ClientProtocolError":
            // The transport is unusable; failing the pending work also wakes shell/config recovery.
            // Use a connection error so an outbox replay uses the same T3 command ID.
            throw T3ClientError.invalidFrame
        default:
            break
        }
    }

    private func timeoutUnary(id: Int) {
        guard let continuation = unary.removeValue(forKey: id) else { return }
        sendRaw(#"{"_tag":"Interrupt","requestId":\#(id),"interruptors":[]}"#)
        continuation.resume(throwing: T3CodeError.timeout)
    }

    private func cancelUnary(id: Int) {
        guard let continuation = unary.removeValue(forKey: id) else { return }
        sendRaw(#"{"_tag":"Interrupt","requestId":\#(id),"interruptors":[]}"#)
        continuation.resume(throwing: CancellationError())
    }

    private func describe(_ exit: RPCExit?) -> String {
        guard let exit else { return "未知错误" }
        if let cause = exit.cause, let first = cause.first {
            if case .object(let fields) = first {
                for key in ["error", "failure", "defect"] {
                    if let detail = fields[key] {
                        let object = detail.objectValue
                        return object?["message"]?.displayText ?? object?["detail"]?.displayText
                            ?? object?["_tag"]?.displayText ?? detail.displayText
                    }
                }
                return fields["message"]?.displayText ?? first.displayText
            }
            return first.displayText
        }
        return exit.kind
    }

    private func interrupt(id: Int) {
        guard let continuation = streams.removeValue(forKey: id) else { return }
        sendRaw(#"{"_tag":"Interrupt","requestId":\#(id),"interruptors":[]}"#)
        continuation.finish(throwing: CancellationError())
    }

    private func fail(id: Int, error: Error) {
        unary.removeValue(forKey: id)?.resume(throwing: error)
        streams.removeValue(forKey: id)?.finish(throwing: error)
    }

    private func finishStream(id: Int, error: Error) {
        streams.removeValue(forKey: id)?.finish(throwing: error)
    }

    private func reportDrop() {
        let handler = dropHandler
        dropHandler = nil
        handler?()
    }

    private func failAll(with error: Error) {
        let pendingUnary = unary
        let pendingStreams = streams
        unary.removeAll()
        streams.removeAll()
        for continuation in pendingUnary.values { continuation.resume(throwing: error) }
        for continuation in pendingStreams.values { continuation.finish(throwing: error) }
    }
}

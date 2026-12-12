import Foundation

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

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "T3 地址无效。"
        case .httpStatus(let code, let detail):
            if code == 401 || code == 403 {
                return "T3 鉴权失败（\(code)），请重新配对。"
            }
            return detail.isEmpty ? "T3 请求失败（HTTP \(code)）" : detail
        case .unsupportedProtocol(let version):
            return "T3 协议版本不匹配（服务端 \(version.map(String.init) ?? "未知")，需要 2）。"
        case .notConnected:
            return "尚未连接 T3。"
        case .serverFailure(let detail):
            return "T3 返回错误：\(detail)"
        case .connectionClosed:
            return "T3 连接已断开。"
        }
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

private struct RPCFrame: Decodable {
    let kind: String
    let requestId: Int?
    let values: [CodeJSONValue]?
    let exit: RPCExit?
    let defect: String?

    enum CodingKeys: String, CodingKey {
        case kind = "_tag"
        case requestId
        case values
        case exit
        case defect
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

actor T3Client {
    static let protocolVersion = 2

    private let credentials: T3Credentials
    private let session: URLSession
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var nextRequestId = 1
    private var lastActivityAt = Date()
    private var unansweredPings = 0
    private var unary: [Int: CheckedContinuation<CodeJSONValue, Error>] = [:]
    private var streams: [Int: AsyncThrowingStream<CodeJSONValue, Error>.Continuation] = [:]

    /// socket 意外死亡时的回调（主动 disconnect 不触发）——让上层立刻把状态点改成「重连中」，
    /// 而不是等下一次请求超时才发现。
    private var dropHandler: (@Sendable () -> Void)?

    init(credentials: T3Credentials, session: URLSession = .shared) {
        self.credentials = credentials
        self.session = session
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
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")" }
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

    private func fetchWebSocketTicket() async throws -> String {
        var request = URLRequest(url: credentials.baseURL.appendingPathComponent("api/auth/websocket-ticket/rpc"))
        request.httpMethod = "POST"
        request.setValue("Bearer \(credentials.accessToken)", forHTTPHeaderField: "Authorization")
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

    func connect() async throws {
        if socket != nil { return }
        let descriptor = try await Self.fetchDescriptor(baseURL: credentials.baseURL, session: session)
        guard descriptor.orchestrationProtocolVersion == Self.protocolVersion else {
            throw T3ClientError.unsupportedProtocol(descriptor.orchestrationProtocolVersion)
        }
        let ticket = try await fetchWebSocketTicket()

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
        ]
        guard let url = components.url else { throw T3ClientError.invalidURL }

        let task = session.webSocketTask(with: url)
        task.resume()
        socket = task
        lastActivityAt = Date()
        unansweredPings = 0
        receiveTask = Task { [weak self] in await self?.receiveLoop() }
        pingTask = Task { [weak self] in await self?.pingLoop() }
    }

    func probeConnection(timeoutSeconds: TimeInterval = 2.5) async -> Bool {
        guard socket != nil else { return false }
        let baseline = lastActivityAt
        sendRaw(#"{"_tag":"Ping"}"#)
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while Date() < deadline {
            if socket == nil { return false }
            if lastActivityAt > baseline { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return socket != nil && lastActivityAt > baseline
    }

    func disconnect() {
        receiveTask?.cancel()
        pingTask?.cancel()
        receiveTask = nil
        pingTask = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        failAll(with: T3ClientError.connectionClosed)
    }

    func call(_ method: String, payload: CodeJSONValue = .object([:])) async throws -> CodeJSONValue {
        let id = takeRequestId()
        return try await withCheckedThrowingContinuation { continuation in
            unary[id] = continuation
            Task {
                do { try await self.send(id: id, method: method, payload: payload) }
                catch { self.fail(id: id, error: error) }
            }
        }
    }

    func subscribe(
        _ method: String,
        payload: CodeJSONValue = .object([:])
    ) -> AsyncThrowingStream<CodeJSONValue, Error> {
        let id = takeRequestId()
        let (stream, continuation) = AsyncThrowingStream<CodeJSONValue, Error>.makeStream()
        streams[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.interrupt(id: id) }
        }
        Task {
            do { try await self.send(id: id, method: method, payload: payload) }
            catch { self.finishStream(id: id, error: error) }
        }
        return stream
    }

    // MARK: - Internals

    private func takeRequestId() -> Int {
        defer { nextRequestId += 1 }
        return nextRequestId
    }

    private func send(id: Int, method: String, payload: CodeJSONValue) async throws {
        guard let socket else { throw T3ClientError.notConnected }
        let data = try JSONEncoder().encode(RPCRequest(id: id, method: method, payload: payload))
        guard let text = String(data: data, encoding: .utf8) else { throw T3ClientError.invalidURL }
        try await socket.send(.string(text))
    }

    private func sendRaw(_ text: String) {
        guard let socket else { return }
        Task { try? await socket.send(.string(text)) }
    }

    private func receiveLoop() async {
        guard let socket else { return }
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                switch message {
                case .string(let text):
                    handle(Data(text.utf8))
                case .data(let data):
                    handle(data)
                @unknown default:
                    break
                }
            } catch {
                guard !Task.isCancelled else { return }
                socket.cancel(with: .abnormalClosure, reason: nil)
                self.socket = nil
                failAll(with: error)
                reportDrop()
                return
            }
        }
    }

    private func pingLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            if let socket, unansweredPings >= 3 {
                socket.cancel(with: .abnormalClosure, reason: nil)
                self.socket = nil
                failAll(with: T3ClientError.connectionClosed)
                reportDrop()
                return
            }
            unansweredPings += 1
            sendRaw(#"{"_tag":"Ping"}"#)
        }
    }

    private func handle(_ data: Data) {
        guard let frame = try? JSONDecoder().decode(RPCFrame.self, from: data) else { return }
        lastActivityAt = Date()
        unansweredPings = 0
        switch frame.kind {
        case "Chunk":
            guard let id = frame.requestId else { return }
            sendRaw(#"{"_tag":"Ack","requestId":\#(id)}"#)
            guard let continuation = streams[id] else { return }
            for value in frame.values ?? [] { continuation.yield(value) }
        case "Exit":
            guard let id = frame.requestId else { return }
            sendRaw(#"{"_tag":"Ack","requestId":\#(id)}"#)
            if let continuation = unary.removeValue(forKey: id) {
                if frame.exit?.kind == "Success", let value = frame.exit?.value {
                    continuation.resume(returning: value)
                } else {
                    continuation.resume(throwing: T3ClientError.serverFailure(describe(frame.exit)))
                }
            }
            streams.removeValue(forKey: id)?.finish()
        case "Pong":
            break
        default:
            failAll(with: T3ClientError.serverFailure(frame.defect ?? frame.kind))
        }
    }

    private func describe(_ exit: RPCExit?) -> String {
        guard let exit else { return "未知错误" }
        if let cause = exit.cause, let first = cause.first {
            if case .object(let fields) = first {
                return fields["defect"]?.displayText ?? fields["message"]?.displayText ?? first.displayText
            }
            return first.displayText
        }
        return exit.kind
    }

    private func interrupt(id: Int) {
        guard streams.removeValue(forKey: id) != nil else { return }
        sendRaw(#"{"_tag":"Interrupt","requestId":\#(id),"interruptors":[]}"#)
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

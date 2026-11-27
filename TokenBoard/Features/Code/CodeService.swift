import Foundation

enum CodeServiceError: LocalizedError, Sendable {
    case notConfigured
    case missingToken
    case httpStatus(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置网关地址，请前往「设置 → 连接器」完成配对。"
        case .missingToken:
            return "缺少访问令牌，请在「设置 → 连接器」中填写 Bearer Token。"
        case .httpStatus(let code, let detail):
            if code == 401 || code == 403 {
                return "网关鉴权失败（\(code)），请核对访问令牌。"
            }
            return detail.isEmpty ? "请求失败（HTTP \(code)）" : detail
        case .invalidResponse:
            return "网关返回格式异常"
        }
    }
}

actor CodeClient {
    static let shared = CodeClient()

    private let session = URLSession(
        configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil
    )
    private var preferredBaseURL: String?

    var activeRouteLabel: String {
        if let preferredBaseURL {
            return ConnectionSettings.routeLabel(for: preferredBaseURL)
        }
        if let first = ConnectionSettings.resolvedCandidateURLs().first {
            return ConnectionSettings.routeLabel(for: first)
        }
        return "未配置"
    }

    func resetRoutePreference() {
        preferredBaseURL = nil
    }

    private func setPreferredBaseURL(_ base: String?) {
        preferredBaseURL = base
    }

    func resolveCandidateURLs() async -> [String] {
        var candidates: [String] = []
        #if DEBUG
        if let debugURL = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !debugURL.isEmpty {
            candidates.append(debugURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        #endif

        let dedicated = (SharedStorage.preferences.string(forKey: ClaudeFeaturePreference.codeEndpointKey) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !dedicated.isEmpty,
           let parsed = URLComponents(string: dedicated),
           ConnectionSettings.allowed(parsed) {
            candidates.append(dedicated)
        }

        for item in await ConnectionRouter.shared.candidates() where !candidates.contains(item) {
            candidates.append(item)
        }

        return candidates
    }

    private func resolvedToken() throws -> String {
        #if DEBUG
        if let envToken = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            return envToken
        }
        #endif
        do {
            return try ConnectionSettings.token()
        } catch {
            throw CodeServiceError.missingToken
        }
    }

    private func perform<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> (T, String) {
        let candidates = await resolveCandidateURLs()
        guard !candidates.isEmpty else {
            throw CodeServiceError.notConfigured
        }
        let token = try resolvedToken()
        var lastError: Error = CodeServiceError.invalidResponse

        for base in candidates {
            guard var components = URLComponents(string: base) else { continue }
            let cleanBasePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let joinedPath = cleanBasePath.isEmpty ? "/\(path)" : "/\(cleanBasePath)/\(path)"
            components.path = joinedPath
            if !queryItems.isEmpty {
                components.queryItems = queryItems
            }
            guard let url = components.url else { continue }

            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            if let bodyData {
                request.httpBody = bodyData
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }

            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw CodeServiceError.invalidResponse
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw CodeServiceError.httpStatus(http.statusCode, extractError(from: data))
                }
                let decoded = try JSONDecoder().decode(T.self, from: data)
                preferredBaseURL = base
                return (decoded, ConnectionSettings.routeLabel(for: base))
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if case CodeServiceError.httpStatus(let status, _) = error, (500...599).contains(status) {
                    await ConnectionRouter.shared.invalidate()
                    guard method == "GET" else { throw error }
                } else if ConnectionRouter.canRepeatRequest(method, after: error) {
                    await ConnectionRouter.shared.invalidate()
                } else {
                    if ConnectionRouter.canRepeatRequest("GET", after: error) { await ConnectionRouter.shared.invalidate() }
                    throw error
                }
                lastError = error
            }
        }
        throw lastError
    }

    private func extractError(from data: Data) -> String {
        struct Envelope: Decodable {
            let error: String?
            let message: String?
        }
        if let decoded = try? JSONDecoder().decode(Envelope.self, from: data) {
            return decoded.error ?? decoded.message ?? ""
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    // MARK: - REST APIs

    func fetchStatus() async throws -> (CodeHostStatus, String) {
        try await perform(method: "GET", path: "api/v1/code/status", timeout: 8)
    }

    func listModels(force: Bool = false, engine: String = "pi") async throws -> [CodeModelOption] {
        var items = [URLQueryItem(name: "engine", value: engine)]
        if force { items.append(URLQueryItem(name: "force", value: "1")) }
        let (res, _): (CodeModelsListResponse, String) = try await perform(
            method: "GET",
            path: "api/v1/code/models",
            queryItems: items,
            timeout: 12
        )
        return res.models
    }

    func fetchSessionResources(id: String) async throws -> CodeSessionResourcesResponse {
        let (res, _): (CodeSessionResourcesResponse, String) = try await perform(
            method: "GET",
            path: "api/v1/code/sessions/\(id)/resources",
            timeout: 20
        )
        return res
    }

    func fetchWorkspaces(browse: String? = nil) async throws -> CodeWorkspacesResponse {
        var items: [URLQueryItem] = []
        if let browse, !browse.isEmpty {
            items.append(URLQueryItem(name: "browse", value: browse))
        }
        let (res, _): (CodeWorkspacesResponse, String) = try await perform(
            method: "GET",
            path: "api/v1/code/workspaces",
            queryItems: items
        )
        return res
    }

    func listSessions(engine: String = "pi", cwd: String? = nil, query: String? = nil, force: Bool = false) async throws -> CodeSessionsListResponse {
        var items = [URLQueryItem(name: "engine", value: engine), URLQueryItem(name: "includeArchived", value: "1")]
        if let cwd, !cwd.isEmpty { items.append(URLQueryItem(name: "cwd", value: cwd)) }
        if let query, !query.isEmpty { items.append(URLQueryItem(name: "q", value: query)) }
        if force { items.append(URLQueryItem(name: "force", value: "1")) }
        let (res, _): (CodeSessionsListResponse, String) = try await perform(
            method: "GET",
            path: "api/v1/code/sessions",
            queryItems: items
        )
        return res
    }

    func getSessionDetail(id: String, withResources: Bool = false) async throws -> (CodeSessionDetailResponse, String) {
        let items = [
            URLQueryItem(name: "withResources", value: withResources ? "1" : "0"),
            URLQueryItem(name: "withGit", value: "0"),
        ]
        return try await perform(method: "GET", path: "api/v1/code/sessions/\(id)", queryItems: items, timeout: 15)
    }

    func createSession(
        cwd: String,
        engine: String = "pi",
        model: String? = nil,
        thinkingLevel: String? = nil,
        title: String? = nil,
        prompt: String? = nil
    ) async throws -> CodeSessionDetailResponse {
        struct Body: Encodable {
            let cwd: String
            let engine: String
            let model: String?
            let thinkingLevel: String?
            let title: String?
            let prompt: String?
            let client: String
            let withGit: Bool
        }
        let body = try JSONEncoder().encode(
            Body(cwd: cwd, engine: engine, model: model, thinkingLevel: thinkingLevel, title: title, prompt: prompt, client: "ios", withGit: false)
        )
        let (res, _): (CodeSessionDetailResponse, String) = try await perform(
            method: "POST",
            path: "api/v1/code/sessions",
            bodyData: body,
            timeout: 20
        )
        return res
    }

    func sendMessage(
        sessionId: String,
        text: String,
        mode: String = "prompt",
        attachments: [CodeAttachmentUpload] = []
    ) async throws {
        struct Body: Encodable {
            let text: String
            let mode: String
            let client: String
            let attachments: [CodeAttachmentUpload]?
        }
        struct Ack: Decodable { let accepted: Bool? }
        let body = try JSONEncoder().encode(
            Body(
                text: text,
                mode: mode,
                client: "ios",
                attachments: attachments.isEmpty ? nil : attachments
            )
        )
        let _: (Ack, String) = try await perform(
            method: "POST",
            path: "api/v1/code/sessions/\(sessionId)/messages",
            bodyData: body,
            timeout: attachments.isEmpty ? 15 : 30
        )
    }

    func abort(sessionId: String) async throws {
        struct Body: Encodable { let client: String }
        struct Ack: Decodable { let ok: Bool? }
        let body = try JSONEncoder().encode(Body(client: "ios"))
        let _: (Ack, String) = try await perform(
            method: "POST",
            path: "api/v1/code/sessions/\(sessionId)/abort",
            bodyData: body,
            timeout: 10
        )
    }

    func respondApproval(
        sessionId: String,
        requestId: String,
        confirmed: Bool? = nil,
        value: String? = nil,
        cancelled: Bool = false
    ) async throws {
        struct Body: Encodable {
            let client: String
            let confirmed: Bool?
            let value: String?
            let cancelled: Bool?
        }
        struct Ack: Decodable { let ok: Bool? }
        let body = try JSONEncoder().encode(
            Body(client: "ios", confirmed: confirmed, value: value, cancelled: cancelled ? true : nil)
        )
        let _: (Ack, String) = try await perform(
            method: "POST",
            path: "api/v1/code/sessions/\(sessionId)/approvals/\(requestId)",
            bodyData: body,
            timeout: 10
        )
    }

    func updateConfig(
        sessionId: String,
        model: String? = nil,
        thinkingLevel: String? = nil,
        title: String? = nil
    ) async throws {
        struct Body: Encodable {
            let client: String
            let model: String?
            let thinkingLevel: String?
            let title: String?
        }
        let body = try JSONEncoder().encode(Body(client: "ios", model: model, thinkingLevel: thinkingLevel, title: title))
        let _: ([String: CodeJSONValue], String) = try await perform(
            method: "PATCH",
            path: "api/v1/code/sessions/\(sessionId)/config",
            bodyData: body,
            timeout: 15
        )
    }

    func manageSession(id: String, action: String) async throws {
        let body = try JSONEncoder().encode(["action": action])
        let _: ([String: Bool], String) = try await perform(
            method: "POST", path: "api/v1/code/sessions/\(id)/manage", bodyData: body, timeout: 12
        )
    }

    func fetchDiff(sessionId: String, path: String? = nil) async throws -> CodeDiffResponse {
        var items: [URLQueryItem] = []
        if let path, !path.isEmpty {
            items.append(URLQueryItem(name: "path", value: path))
        }
        let (res, _): (CodeDiffResponse, String) = try await perform(
            method: "GET",
            path: "api/v1/code/sessions/\(sessionId)/diff",
            queryItems: items,
            timeout: 15
        )
        return res
    }

    nonisolated func streamEvents(sessionId: String, afterSeq: Int) -> AsyncThrowingStream<CodeSSEEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let candidates = await resolveCandidateURLs()
                    guard !candidates.isEmpty else {
                        throw CodeServiceError.notConfigured
                    }
                    let token = try await resolvedToken()
                    let decoder = JSONDecoder()
                    var lastError: Error = CodeServiceError.invalidResponse

                    for (index, base) in candidates.enumerated() {
                        if Task.isCancelled { break }
                        guard var components = URLComponents(string: base) else { continue }
                        let cleanBasePath = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        components.path = cleanBasePath.isEmpty
                            ? "/api/v1/code/sessions/\(sessionId)/events"
                            : "/\(cleanBasePath)/api/v1/code/sessions/\(sessionId)/events"
                        components.queryItems = [
                            URLQueryItem(name: "afterSeq", value: String(afterSeq)),
                            URLQueryItem(name: "client", value: "ios"),
                        ]
                        guard let url = components.url else { continue }
                        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 45)
                        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                        request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")

                        var didEmitEvent = false
                        do {
                            let (bytes, response) = try await session.bytes(for: request)
                            guard let http = response as? HTTPURLResponse else {
                                throw CodeServiceError.invalidResponse
                            }
                            guard (200..<300).contains(http.statusCode) else {
                                let err = CodeServiceError.httpStatus(http.statusCode, "事件流建立失败")
                                if (400..<500).contains(http.statusCode) {
                                    await setPreferredBaseURL(base)
                                    throw err
                                }
                                await setPreferredBaseURL(nil)
                                lastError = err
                                await ConnectionRouter.shared.invalidate()
                                continue
                            }

                            await setPreferredBaseURL(base)
                            for try await rawLine in bytes.lines {
                                if Task.isCancelled { break }
                                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                                guard line.hasPrefix("data:") else { continue }
                                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                                guard !payload.isEmpty,
                                      let data = payload.data(using: .utf8),
                                      let event = try? decoder.decode(CodeSSEEvent.self, from: data) else {
                                    continue
                                }
                                didEmitEvent = true
                                continuation.yield(event)
                            }
                            continuation.finish()
                            return
                        } catch let err as CodeServiceError {
                            if case .httpStatus(let code, _) = err, (400..<500).contains(code) {
                                throw err
                            }
                            if didEmitEvent { throw err }
                            await setPreferredBaseURL(nil)
                            lastError = err
                        } catch {
                            if Task.isCancelled || error is CancellationError {
                                throw error
                            }
                            await ConnectionRouter.shared.invalidate()
                            if didEmitEvent { throw error }
                            await setPreferredBaseURL(nil)
                            lastError = error
                        }

                        if index + 1 == candidates.count {
                            throw lastError
                        }
                    }
                    throw lastError
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

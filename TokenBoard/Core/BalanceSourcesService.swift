import Foundation

struct BalanceSourceItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let kind: String
    var name: String
    var enabled: Bool
    var baseUrl: String?
    var serviceType: String?
    var balanceUrl: String?
    var balancePath: String?
    var currency: String?
    var statusPath: String?
    var hasSecret: Bool?
    var maskedSecret: String?
}

struct BalanceSourcesPayload: Codable, Sendable {
    let sources: [BalanceSourceItem]
    var detectedLocalProxy: BalanceAccount?
}

struct CodexLocalQuotaResponse: Codable, Sendable {
    let available: Bool
    var provider: String? = nil
    var source: String? = nil
    var observedAt: Date? = nil
    var accounts: [ProviderAccount] = []
    var stale: Bool? = nil
    var error: String? = nil
}

struct BalanceSourceProbeResult: Codable, Equatable, Sendable {
    let ok: Bool
    var kind: String?
    var serviceType: String?
    var balanceUrl: String?
    var balancePath: String?
    var currency: String?
    var currencySymbol: String?
    var amount: Double?
    var totalAmount: Double?
    var formattedValue: String?
    var unit: String?
    var resolvedUrl: String?
    var expiresAt: String?
    var note: String?
    var error: String?
}

enum BalanceSourcesError: LocalizedError, Sendable {
    case notConfigured
    case missingToken
    case httpStatus(Int, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置 Mac 网关地址，请在「设置 → 连接」完成配对。"
        case .missingToken:
            return "缺少访问令牌，请在「设置 → 连接」中填写 Bearer Token。"
        case .httpStatus(let code, let detail):
            return detail.isEmpty ? "请求失败（HTTP \(code)）" : detail
        case .invalidResponse:
            return "来源服务返回格式异常"
        }
    }
}

actor BalanceSourcesClient {
    static let shared = BalanceSourcesClient()

    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    private func resolveCandidateURLs() async -> [String] {
        var candidates: [String] = []
        #if DEBUG
        if let debugURL = ProcessInfo.processInfo.environment["TB_CHAT_DEBUG_URL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !debugURL.isEmpty {
            candidates.append(debugURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }
        #endif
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
            throw BalanceSourcesError.missingToken
        }
    }

    func fetchSources() async throws -> BalanceSourcesPayload {
        try await perform(method: "GET", path: "api/v1/sources", as: BalanceSourcesPayload.self)
    }

    func fetchCodexLocalQuota(force: Bool = false) async throws -> CodexLocalQuotaResponse {
        let query = force ? [URLQueryItem(name: "force", value: "1")] : []
        return try await perform(
            method: "GET",
            path: "api/v1/codex/quota",
            queryItems: query,
            timeout: 18,
            as: CodexLocalQuotaResponse.self
        )
    }

    func probeSource(
        kind: String,
        name: String? = nil,
        baseUrl: String? = nil,
        apiKey: String? = nil,
        currency: String? = nil,
        balanceUrl: String? = nil,
        balancePath: String? = nil,
        vpnUrl: String? = nil
    ) async throws -> BalanceSourceProbeResult {
        struct ProbeBody: Encodable {
            let kind: String
            let name: String?
            let baseUrl: String?
            let apiKey: String?
            let currency: String?
            let balanceUrl: String?
            let balancePath: String?
            let url: String?
        }
        let body = try JSONEncoder().encode(ProbeBody(
            kind: kind,
            name: name,
            baseUrl: baseUrl,
            apiKey: apiKey,
            currency: currency,
            balanceUrl: balanceUrl,
            balancePath: balancePath,
            url: vpnUrl
        ))
        return try await perform(method: "POST", path: "api/v1/sources/probe", bodyData: body, timeout: 20, as: BalanceSourceProbeResult.self)
    }

    func saveSource(
        id: String? = nil,
        kind: String,
        name: String,
        enabled: Bool = true,
        baseUrl: String? = nil,
        apiKey: String? = nil,
        serviceType: String? = nil,
        balanceUrl: String? = nil,
        balancePath: String? = nil,
        currency: String? = nil,
        vpnUrl: String? = nil
    ) async throws -> BalanceSourcesPayload {
        struct SaveBody: Encodable {
            let id: String?
            let kind: String
            let name: String
            let enabled: Bool
            let baseUrl: String?
            let apiKey: String?
            let serviceType: String?
            let balanceUrl: String?
            let balancePath: String?
            let currency: String?
            let url: String?
        }
        let body = try JSONEncoder().encode(SaveBody(
            id: id,
            kind: kind,
            name: name,
            enabled: enabled,
            baseUrl: baseUrl,
            apiKey: apiKey,
            serviceType: serviceType,
            balanceUrl: balanceUrl,
            balancePath: balancePath,
            currency: currency,
            url: vpnUrl
        ))
        return try await perform(method: "POST", path: "api/v1/sources", bodyData: body, as: BalanceSourcesPayload.self)
    }

    func deleteSource(id: String) async throws -> BalanceSourcesPayload {
        let query = [URLQueryItem(name: "id", value: id)]
        return try await perform(method: "DELETE", path: "api/v1/sources", queryItems: query, as: BalanceSourcesPayload.self)
    }

    private func perform<T: Decodable>(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        timeout: TimeInterval = 15,
        as type: T.Type
    ) async throws -> T {
        let candidates = await resolveCandidateURLs()
        guard !candidates.isEmpty else {
            throw BalanceSourcesError.notConfigured
        }
        let token = try resolvedToken()
        var lastError: Error = BalanceSourcesError.invalidResponse

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for base in candidates {
            guard var components = URLComponents(string: base) else { continue }
            let cleanBase = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            components.path = cleanBase.isEmpty ? "/\(path)" : "/\(cleanBase)/\(path)"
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
                    throw BalanceSourcesError.invalidResponse
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw BalanceSourcesError.httpStatus(http.statusCode, extractError(from: data))
                }
                let decoded = try decoder.decode(T.self, from: data)
                return decoded
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if case BalanceSourcesError.httpStatus(let status, _) = error, (500...599).contains(status) {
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
        struct Envelope: Decodable { let error: String? }
        return (try? JSONDecoder().decode(Envelope.self, from: data).error) ?? ""
    }
}

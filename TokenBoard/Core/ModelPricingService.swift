import Foundation

struct ModelPriceEntry: Codable, Identifiable, Hashable, Sendable {
    let provider: String
    let model: String
    var currency: String
    var input: Double
    var output: Double
    var cacheRead: Double
    var cacheWrite: Double
    var hasSchedule: Bool? = nil
    var hasTiers: Bool? = nil
    /// builtin / custom / litellm —— 这一行价格从哪来
    var source: String? = nil

    var id: String { "\(provider.lowercased())::\(model.lowercased())" }

    var currencySymbol: String {
        currency.uppercased() == "CNY" ? "¥" : "$"
    }
}

struct UnpricedModelItem: Codable, Identifiable, Hashable, Sendable {
    let provider: String
    let model: String
    var source: String? = nil
    var tokenCount: Int
    var requestCount: Int

    var id: String { "\(provider.lowercased())::\(model.lowercased())" }
}

struct ModelPricesPayload: Codable, Equatable, Sendable {
    let fxUsdCny: Double
    let official: [ModelPriceEntry]
    var remote: [ModelPriceEntry] = []
    let custom: [ModelPriceEntry]
    let unpriced: [UnpricedModelItem]
    /// 实际读到过使用记录的 CLI 来源（后端采集），provider 选择器只列这些
    var providers: [String] = []
    var fxUpdatedAt: String? = nil
    var fxSource: String? = nil
    var remoteSyncedAt: String? = nil
    var remoteSource: String? = nil
    var remoteModelCount: Int? = nil
}

enum ModelPricingError: LocalizedError, Sendable {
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
            return "价格服务返回格式异常"
        }
    }
}

actor ModelPricingClient {
    static let shared = ModelPricingClient()

    private static var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("model-prices-cache.json")
    }

    nonisolated static func loadCachedSync() -> ModelPricesPayload? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        return try? JSONDecoder().decode(ModelPricesPayload.self, from: data)
    }

    private func saveCache(_ payload: ModelPricesPayload) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        try? FileManager.default.createDirectory(at: Self.cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.cacheURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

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
            throw ModelPricingError.missingToken
        }
    }

    func fetchPrices() async throws -> ModelPricesPayload {
        try await perform(method: "GET", path: "api/v1/prices")
    }

    func syncRemotePrices() async throws -> ModelPricesPayload {
        try await perform(method: "POST", path: "api/v1/prices/sync", timeout: 25)
    }

    func upsertPrice(
        provider: String,
        model: String,
        currency: String,
        input: Double,
        output: Double,
        cacheRead: Double,
        cacheWrite: Double
    ) async throws -> ModelPricesPayload {
        struct Payload: Encodable {
            let provider: String
            let model: String
            let currency: String
            let input: Double
            let output: Double
            let cacheRead: Double
            let cacheWrite: Double
        }
        let body = try JSONEncoder().encode(Payload(
            provider: provider,
            model: model,
            currency: currency,
            input: input,
            output: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite
        ))
        return try await perform(method: "PUT", path: "api/v1/prices", bodyData: body)
    }

    func deletePrice(provider: String, model: String) async throws -> ModelPricesPayload {
        let query = [
            URLQueryItem(name: "provider", value: provider),
            URLQueryItem(name: "model", value: model)
        ]
        return try await perform(method: "DELETE", path: "api/v1/prices", queryItems: query)
    }

    private func perform(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        bodyData: Data? = nil,
        timeout: TimeInterval = 15
    ) async throws -> ModelPricesPayload {
        let candidates = await resolveCandidateURLs()
        guard !candidates.isEmpty else {
            throw ModelPricingError.notConfigured
        }
        let token = try resolvedToken()
        var lastError: Error = ModelPricingError.invalidResponse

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
                    throw ModelPricingError.invalidResponse
                }
                guard (200..<300).contains(http.statusCode) else {
                    throw ModelPricingError.httpStatus(http.statusCode, extractError(from: data))
                }
                let decoded = try JSONDecoder().decode(ModelPricesPayload.self, from: data)
                saveCache(decoded)
                return decoded
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if case ModelPricingError.httpStatus(let status, _) = error, (500...599).contains(status) {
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

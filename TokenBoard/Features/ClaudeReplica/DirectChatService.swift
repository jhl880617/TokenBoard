import Foundation
import Security

private let directEphemeralSession = URLSession(
    configuration: .ephemeral,
    delegate: NoRedirectDelegate(),
    delegateQueue: nil
)

// MARK: - Channel & Direct Provider Models

enum ChatChannelMode: String, CaseIterable, Identifiable, Sendable {
    case gateway
    case direct

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gateway: "Mac 网关"
        case .direct: "直连 API"
        }
    }

    var shortBadge: String {
        switch self {
        case .gateway: "网关"
        case .direct: "直连"
        }
    }
}

enum ChatGatewayModelSettings {
    static let modelKey = "tokenboard.chat.gateway.model"

    static var model: String {
        get { UserDefaults.standard.string(forKey: modelKey) ?? "" }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelKey) }
    }
}

enum DirectChatProviderProtocol: String, CaseIterable, Identifiable, Sendable {
    case openAICompatible = "openai_compatible"
    case anthropic = "anthropic"
    case gemini = "gemini"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .openAICompatible: "OpenAI 兼容"
        case .anthropic: "Anthropic"
        case .gemini: "Google Gemini"
        }
    }
}

enum DirectWebSearchMode: String, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case nativeOnly = "native_only"
    case tavily = "tavily"
    case off = "off"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "自动（原生优先 + 通用检索兜底）"
        case .nativeOnly: "仅官方原生联网"
        case .tavily: "Tavily 检索增强"
        case .off: "关闭联网检索"
        }
    }

    var shortTitle: String {
        switch self {
        case .auto: "自动"
        case .nativeOnly: "仅原生"
        case .tavily: "Tavily"
        case .off: "关闭"
        }
    }
}

struct DirectChatPreset: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let providerProtocol: DirectChatProviderProtocol
    let defaultBaseURL: String
    let defaultModel: String
    let searchHint: String

    static let all: [DirectChatPreset] = [
        DirectChatPreset(
            id: "openai",
            title: "OpenAI",
            providerProtocol: .openAICompatible,
            defaultBaseURL: "https://api.openai.com/v1",
            defaultModel: "gpt-4o",
            searchHint: "支持官方 Responses API 原生 `web_search_preview`"
        ),
        DirectChatPreset(
            id: "deepseek",
            title: "DeepSeek",
            providerProtocol: .openAICompatible,
            defaultBaseURL: "https://api.deepseek.com/v1",
            defaultModel: "deepseek-chat",
            searchHint: "自动模式下使用轻量通用网页检索或 Tavily 注入参考来源"
        ),
        DirectChatPreset(
            id: "openrouter",
            title: "OpenRouter",
            providerProtocol: .openAICompatible,
            defaultBaseURL: "https://openrouter.ai/api/v1",
            defaultModel: "anthropic/claude-sonnet-4",
            searchHint: "自动附加 OpenRouter 原生 `:online` / `web` 插件检索"
        ),
        DirectChatPreset(
            id: "anthropic",
            title: "Anthropic",
            providerProtocol: .anthropic,
            defaultBaseURL: "https://api.anthropic.com",
            defaultModel: "claude-sonnet-4-20250514",
            searchHint: "支持官方原生 `web_search_20250305` 与思考流"
        ),
        DirectChatPreset(
            id: "gemini",
            title: "Gemini",
            providerProtocol: .gemini,
            defaultBaseURL: "https://generativelanguage.googleapis.com/v1beta",
            defaultModel: "gemini-2.5-flash",
            searchHint: "支持官方原生 `google_search` 接地搜索与引用来源"
        ),
        DirectChatPreset(
            id: "custom",
            title: "自定义中转",
            providerProtocol: .openAICompatible,
            defaultBaseURL: "",
            defaultModel: "",
            searchHint: "兼容各类 OpenAI / Anthropic / Gemini 协议中转站，自动适配检索"
        ),
    ]

    static func matching(id: String?) -> DirectChatPreset {
        all.first { $0.id == id } ?? all[0]
    }
}

struct DirectChatConfig: Equatable, Sendable {
    var providerProtocol: DirectChatProviderProtocol
    var baseURL: String
    var model: String
    var apiKey: String
    var webSearchMode: DirectWebSearchMode
    var tavilyKey: String
}

struct DirectPersonalProfileData: Codable, Equatable, Sendable {
    var fullName = ""
    var nickname = ""
    var instructions = ""
    var avatar: Data?
}

// MARK: - Keychain & UserDefaults Settings

enum DirectChatSettings {
    static let channelModeKey = "tokenboard.chat.channelMode"
    static let presetIDKey = "tokenboard.chat.direct.presetID"
    static let protocolKey = "tokenboard.chat.direct.protocol"
    static let baseURLKey = "tokenboard.chat.direct.baseURL"
    static let modelKey = "tokenboard.chat.direct.model"
    static let webSearchModeKey = "tokenboard.chat.direct.webSearchMode"

    private static let apiKeyService = "local.tokenboard.chat.direct"
    private static let apiKeyAccount = "api-key"
    private static let searchKeyService = "local.tokenboard.chat.search"
    private static let tavilyKeyAccount = "tavily-key"

    static var channelMode: ChatChannelMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: channelModeKey),
                  let mode = ChatChannelMode(rawValue: raw) else {
                return .gateway
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: channelModeKey)
        }
    }

    static var isDirectMode: Bool {
        channelMode == .direct
    }

    static var presetID: String {
        get { UserDefaults.standard.string(forKey: presetIDKey) ?? "openai" }
        set { UserDefaults.standard.set(newValue, forKey: presetIDKey) }
    }

    static var providerProtocol: DirectChatProviderProtocol {
        get {
            guard let raw = UserDefaults.standard.string(forKey: protocolKey),
                  let proto = DirectChatProviderProtocol(rawValue: raw) else {
                return .openAICompatible
            }
            return proto
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: protocolKey)
        }
    }

    static var baseURL: String {
        get {
            UserDefaults.standard.string(forKey: baseURLKey) ?? DirectChatPreset.all[0].defaultBaseURL
        }
        set {
            UserDefaults.standard.set(DirectChatURLHelper.normalizedBaseURL(newValue), forKey: baseURLKey)
        }
    }

    static var model: String {
        get {
            UserDefaults.standard.string(forKey: modelKey) ?? DirectChatPreset.all[0].defaultModel
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: modelKey)
        }
    }

    static var webSearchMode: DirectWebSearchMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: webSearchModeKey),
                  let mode = DirectWebSearchMode(rawValue: raw) else {
                return .auto
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: webSearchModeKey)
        }
    }

    static var isConfigured: Bool {
        let cfg = currentConfig
        guard let url = URL(string: DirectChatURLHelper.normalizedBaseURL(cfg.baseURL)),
              let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty,
              scheme == "https" || (scheme == "http" && ConnectionSettings.isPrivateOrLocalHost(host)) else {
            return false
        }
        return !cfg.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static var currentConfig: DirectChatConfig {
        DirectChatConfig(
            providerProtocol: providerProtocol,
            baseURL: baseURL,
            model: model,
            apiKey: apiKey(),
            webSearchMode: webSearchMode,
            tavilyKey: tavilyKey()
        )
    }

    static func save(
        mode: ChatChannelMode,
        presetID: String,
        providerProtocol: DirectChatProviderProtocol,
        baseURL: String,
        model: String,
        apiKey: String,
        webSearchMode: DirectWebSearchMode,
        tavilyKey: String
    ) throws {
        channelMode = mode
        Self.presetID = presetID
        Self.providerProtocol = providerProtocol
        Self.baseURL = baseURL
        Self.model = model
        Self.webSearchMode = webSearchMode
        try saveKeychainSecret(apiKey, service: apiKeyService, account: apiKeyAccount, simFallbackKey: "sim.direct.apiKey")
        try saveKeychainSecret(tavilyKey, service: searchKeyService, account: tavilyKeyAccount, simFallbackKey: "sim.direct.tavilyKey")
    }

    static func apiKey() -> String {
        readKeychainSecret(service: apiKeyService, account: apiKeyAccount, simFallbackKey: "sim.direct.apiKey")
    }

    static func tavilyKey() -> String {
        readKeychainSecret(service: searchKeyService, account: tavilyKeyAccount, simFallbackKey: "sim.direct.tavilyKey")
    }

    private static var localProfileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TokenBoard", isDirectory: true)
            .appendingPathComponent("claude_direct_profile.json")
    }

    static func loadLocalProfile() -> DirectPersonalProfileData {
        guard let data = try? Data(contentsOf: localProfileURL),
              let decoded = try? JSONDecoder().decode(DirectPersonalProfileData.self, from: data) else {
            return DirectPersonalProfileData()
        }
        return decoded
    }

    static func saveLocalProfile(_ profile: DirectPersonalProfileData) throws {
        let url = localProfileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let data = try encoder.encode(profile)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func readKeychainSecret(service: String, account: String, simFallbackKey: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            return UserDefaults.standard.string(forKey: simFallbackKey) ?? ""
        }
        #endif
        guard status == errSecSuccess,
              let data = result as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    private static func saveKeychainSecret(_ secret: String, service: String, account: String, simFallbackKey: String) throws {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        guard !trimmed.isEmpty else {
            SecItemDelete(query as CFDictionary)
            #if DEBUG && targetEnvironment(simulator)
            UserDefaults.standard.removeObject(forKey: simFallbackKey)
            #endif
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: Data(trimmed.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            UserDefaults.standard.set(trimmed, forKey: simFallbackKey)
            return
        }
        #endif
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            let added = SecItemAdd(item as CFDictionary, nil)
            guard added == errSecSuccess else {
                throw DirectChatError.keychain
            }
        } else if status != errSecSuccess {
            throw DirectChatError.keychain
        }
    }
}

// MARK: - Errors & Parsed Output Models

enum DirectChatError: LocalizedError, Sendable {
    case notConfigured
    case invalidURL
    case missingModel
    case missingAPIKey
    case keychain
    case httpStatus(Int, String)
    case invalidResponse
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未完成直连 API 配置，请在「设置 → Chat 通道」填入地址、模型与密钥。"
        case .invalidURL:
            return "直连 Base URL 格式无效（公网地址请使用 https://，局域网可用 http://）。"
        case .missingModel:
            return "请填写要使用的模型 ID。"
        case .missingAPIKey:
            return "请填写 API Key。"
        case .keychain:
            return "无法保存密钥到系统钥匙串。"
        case .httpStatus(let code, let detail):
            if code == 401 || code == 403 {
                return "API Key 鉴权失败（\(code)），请核对密钥与权限。"
            }
            return detail.isEmpty ? "直连请求失败（HTTP \(code)）" : "直连请求失败（\(code)）：\(detail)"
        case .invalidResponse:
            return "上游模型返回了无法解析的响应格式。"
        case .serverError(let message):
            return message.isEmpty ? "上游模型返回错误。" : message
        }
    }
}

struct DirectWebSource: Equatable, Sendable {
    let url: URL
    var title: String?
    var snippet: String?
}

struct DirectParsedDetails: Equatable, Sendable {
    var summary: [String]?
    var sources: [DirectWebSource]?
    var searchQueries: [String]?
    var contextTokens: Int?
}

enum DirectParsedEvent: Equatable, Sendable {
    case thinking(String)
    case delta(String)
    case details(DirectParsedDetails)
    case done
}

struct DirectSSEStreamState: Sendable {
    var usage = DirectChatTokenUsage()
    var lastEventName: String? = nil
    var activeToolName: String? = nil
    var collectedQueries: [String] = []
}

// MARK: - URL Helper

enum DirectChatURLHelper {
    static func normalizedBaseURL(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix("/") {
            cleaned.removeLast()
        }
        return cleaned
    }

    static func host(of baseURL: String) -> String {
        URLComponents(string: normalizedBaseURL(baseURL))?.host?.lowercased() ?? ""
    }

    static func isOfficialOpenAIHost(_ baseURL: String) -> Bool {
        let h = host(of: baseURL)
        return h == "api.openai.com" || h.hasSuffix(".openai.com")
    }

    static func isOpenRouterHost(_ baseURL: String) -> Bool {
        let h = host(of: baseURL)
        return h == "openrouter.ai" || h.hasSuffix(".openrouter.ai")
    }

    static func supportsNativeWebSearch(protocol proto: DirectChatProviderProtocol, baseURL: String) -> Bool {
        switch proto {
        case .anthropic, .gemini:
            return true
        case .openAICompatible:
            return isOfficialOpenAIHost(baseURL) || isOpenRouterHost(baseURL)
        }
    }

    static func resolveEndpoint(
        protocol proto: DirectChatProviderProtocol,
        baseURL: String,
        model: String,
        useOpenAIResponses: Bool = false,
        stream: Bool = true
    ) throws -> URL {
        let norm = normalizedBaseURL(baseURL)
        guard !norm.isEmpty,
              let comps = URLComponents(string: norm),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            throw DirectChatError.invalidURL
        }

        let path = comps.path
        switch proto {
        case .openAICompatible:
            let suffix = useOpenAIResponses ? "responses" : "chat/completions"
            if path.hasSuffix("/chat/completions") {
                if useOpenAIResponses {
                    let prefix = String(norm.dropLast("/chat/completions".count))
                    guard let u = URL(string: "\(prefix)/responses") else { throw DirectChatError.invalidURL }
                    return u
                }
                guard let u = URL(string: norm) else { throw DirectChatError.invalidURL }
                return u
            }
            if path.hasSuffix("/responses") {
                if !useOpenAIResponses {
                    let prefix = String(norm.dropLast("/responses".count))
                    guard let u = URL(string: "\(prefix)/chat/completions") else { throw DirectChatError.invalidURL }
                    return u
                }
                guard let u = URL(string: norm) else { throw DirectChatError.invalidURL }
                return u
            }
            let target: String
            if hasVersionPathComponent(path) {
                target = "\(norm)/\(suffix)"
            } else if path.isEmpty || path == "/" {
                target = "\(norm)/v1/\(suffix)"
            } else {
                target = "\(norm)/\(suffix)"
            }
            guard let url = URL(string: target) else { throw DirectChatError.invalidURL }
            return url

        case .anthropic:
            if path.hasSuffix("/messages") {
                guard let u = URL(string: norm) else { throw DirectChatError.invalidURL }
                return u
            }
            let target: String
            if hasVersionPathComponent(path) {
                target = "\(norm)/messages"
            } else {
                target = "\(norm)/v1/messages"
            }
            guard let url = URL(string: target) else { throw DirectChatError.invalidURL }
            return url

        case .gemini:
            var cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanModel.hasPrefix("models/") {
                cleanModel = String(cleanModel.dropFirst("models/".count))
            }
            guard !cleanModel.isEmpty else { throw DirectChatError.missingModel }
            let encodedModel = cleanModel.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? cleanModel
            let baseWithVersion: String
            if hasVersionPathComponent(path) {
                baseWithVersion = norm
            } else {
                baseWithVersion = "\(norm)/v1beta"
            }
            let action = stream ? "streamGenerateContent?alt=sse" : "generateContent"
            guard let url = URL(string: "\(baseWithVersion)/models/\(encodedModel):\(action)") else {
                throw DirectChatError.invalidURL
            }
            return url
        }
    }

    static func resolveModelsEndpoint(protocol proto: DirectChatProviderProtocol, baseURL: String) throws -> URL {
        let norm = normalizedBaseURL(baseURL)
        guard !norm.isEmpty,
              let comps = URLComponents(string: norm),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            throw DirectChatError.invalidURL
        }
        var base = norm
        for tail in ["/chat/completions", "/responses", "/messages"] {
            if base.hasSuffix(tail) {
                base = String(base.dropLast(tail.count))
                break
            }
        }
        let path = URLComponents(string: base)?.path ?? ""
        let target: String
        switch proto {
        case .openAICompatible, .anthropic:
            target = hasVersionPathComponent(path) ? "\(base)/models" : "\(base)/v1/models"
        case .gemini:
            target = hasVersionPathComponent(path) ? "\(base)/models" : "\(base)/v1beta/models"
        }
        guard let url = URL(string: target) else { throw DirectChatError.invalidURL }
        return url
    }

    private static func hasVersionPathComponent(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let last = trimmed.split(separator: "/").last else { return false }
        let s = last.lowercased()
        guard s.hasPrefix("v"), s.count >= 2 else { return false }
        return s.dropFirst().first?.isNumber == true
    }
}

// MARK: - Pure SSE & HTML Parsers

enum DirectChatParsers {
    static func extractErrorMessage(from data: Data) -> String {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        if let errObj = json["error"] as? [String: Any],
           let msg = errObj["message"] as? String, !msg.isEmpty {
            return msg
        }
        if let errStr = json["error"] as? String, !errStr.isEmpty {
            return errStr
        }
        if let msg = json["message"] as? String, !msg.isEmpty {
            return msg
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func parseSSEFrameLine(
        _ rawLine: String,
        protocol proto: DirectChatProviderProtocol,
        useOpenAIResponses: Bool,
        state: inout DirectSSEStreamState
    ) throws -> [DirectParsedEvent] {
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            state.lastEventName = nil
            return []
        }
        if trimmed.hasPrefix(":") {
            return []
        }
        if trimmed.hasPrefix("event:") {
            state.lastEventName = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            return []
        }
        guard trimmed.hasPrefix("data:") else { return [] }
        let payload = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
        if payload.isEmpty { return [] }
        if payload == "[DONE]" {
            return [.done]
        }
        let currentEvent = state.lastEventName
        state.lastEventName = nil
        switch proto {
        case .openAICompatible:
            if useOpenAIResponses {
                return try parseOpenAIResponsesSSEData(payload, eventName: currentEvent, state: &state)
            }
            return try parseOpenAIChatSSEData(payload, state: &state)
        case .anthropic:
            return try parseAnthropicSSEData(payload, eventName: currentEvent, state: &state)
        case .gemini:
            return try parseGeminiSSEData(payload, state: &state)
        }
    }

    static func parseOpenAIChatSSEData(_ payload: String, state: inout DirectSSEStreamState) throws -> [DirectParsedEvent] {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        state.usage.capture(obj)
        if let errObj = obj["error"] as? [String: Any],
           let msg = errObj["message"] as? String, !msg.isEmpty {
            throw DirectChatError.serverError(msg)
        }
        var out: [DirectParsedEvent] = []
        var sources: [DirectWebSource] = []

        if let rawCitations = obj["citations"] as? [String] {
            for raw in rawCitations {
                if let url = validWebURL(raw) {
                    sources.append(DirectWebSource(url: url, title: nil, snippet: nil))
                }
            }
        }

        if let choices = obj["choices"] as? [[String: Any]], let first = choices.first {
            if let delta = first["delta"] as? [String: Any] {
                if let reasoning = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String),
                   !reasoning.isEmpty {
                    out.append(.thinking(reasoning))
                }
                if let content = delta["content"] as? String, !content.isEmpty {
                    out.append(.delta(content))
                }
                sources.append(contentsOf: extractOpenAIAnnotations(delta["annotations"]))
            } else if let msg = first["message"] as? [String: Any] {
                if let reasoning = (msg["reasoning_content"] as? String) ?? (msg["reasoning"] as? String),
                   !reasoning.isEmpty {
                    out.append(.thinking(reasoning))
                }
                if let content = msg["content"] as? String, !content.isEmpty {
                    out.append(.delta(content))
                }
                sources.append(contentsOf: extractOpenAIAnnotations(msg["annotations"]))
            }
        }

        let contextTokens = extractTokenCount(from: obj["usage"] as? [String: Any], keys: ["total_tokens"])
        if !sources.isEmpty || contextTokens != nil {
            out.append(.details(DirectParsedDetails(
                summary: nil,
                sources: sources.isEmpty ? nil : deduplicateSources(sources),
                searchQueries: nil,
                contextTokens: contextTokens
            )))
        }
        return out
    }

    static func parseOpenAIResponsesSSEData(
        _ payload: String,
        eventName: String?,
        state: inout DirectSSEStreamState
    ) throws -> [DirectParsedEvent] {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        state.usage.capture(obj)
        let kind = (obj["type"] as? String) ?? eventName ?? ""
        switch kind {
        case "response.output_text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                return [.delta(delta)]
            }
        case "response.reasoning_summary_text.delta", "response.reasoning_text.delta":
            if let delta = obj["delta"] as? String, !delta.isEmpty {
                return [.thinking(delta)]
            }
        case "response.output_text.annotation.added":
            if let ann = obj["annotation"] as? [String: Any],
               let rawURL = ann["url"] as? String,
               let url = validWebURL(rawURL) {
                let title = ann["title"] as? String
                return [.details(DirectParsedDetails(
                    summary: nil,
                    sources: [DirectWebSource(url: url, title: title, snippet: nil)],
                    searchQueries: nil,
                    contextTokens: nil
                ))]
            }
        case "response.web_search_call.completed":
            if let q = obj["query"] as? String, !q.isEmpty {
                state.collectedQueries.append(q)
                return [.details(DirectParsedDetails(summary: nil, sources: nil, searchQueries: state.collectedQueries, contextTokens: nil))]
            }
        case "response.completed":
            var events: [DirectParsedEvent] = []
            if let resp = obj["response"] as? [String: Any] {
                let tokens = extractTokenCount(from: resp["usage"] as? [String: Any], keys: ["total_tokens"])
                var collectedSources: [DirectWebSource] = []
                if let output = resp["output"] as? [[String: Any]] {
                    for item in output {
                        if let action = item["action"] as? [String: Any],
                           let q = action["query"] as? String, !q.isEmpty,
                           !state.collectedQueries.contains(q) {
                            state.collectedQueries.append(q)
                        }
                        if let contents = item["content"] as? [[String: Any]] {
                            for block in contents {
                                collectedSources.append(contentsOf: extractOpenAIAnnotations(block["annotations"]))
                            }
                        }
                    }
                }
                if tokens != nil || !collectedSources.isEmpty || !state.collectedQueries.isEmpty {
                    events.append(.details(DirectParsedDetails(
                        summary: nil,
                        sources: collectedSources.isEmpty ? nil : deduplicateSources(collectedSources),
                        searchQueries: state.collectedQueries.isEmpty ? nil : state.collectedQueries,
                        contextTokens: tokens
                    )))
                }
            }
            events.append(.done)
            return events
        case "response.failed", "error":
            let errMsg = extractErrorMessage(from: data)
            throw DirectChatError.serverError(errMsg.isEmpty ? "OpenAI Responses 返回错误" : errMsg)
        default:
            break
        }
        return []
    }

    static func parseAnthropicSSEData(
        _ payload: String,
        eventName: String?,
        state: inout DirectSSEStreamState
    ) throws -> [DirectParsedEvent] {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        state.usage.capture(obj)
        let kind = (obj["type"] as? String) ?? eventName ?? ""
        switch kind {
        case "content_block_start":
            guard let block = obj["content_block"] as? [String: Any],
                  let blockType = block["type"] as? String else { return [] }
            if blockType == "server_tool_use" {
                state.activeToolName = block["name"] as? String
                if let input = block["input"] as? [String: Any],
                   let q = input["query"] as? String, !q.isEmpty,
                   !state.collectedQueries.contains(q) {
                    state.collectedQueries.append(q)
                    return [.details(DirectParsedDetails(summary: nil, sources: nil, searchQueries: state.collectedQueries, contextTokens: nil))]
                }
            } else if blockType == "web_search_tool_result",
                      let items = block["content"] as? [[String: Any]] {
                let sources = items.compactMap { entry -> DirectWebSource? in
                    guard let rawURL = entry["url"] as? String, let url = validWebURL(rawURL) else { return nil }
                    return DirectWebSource(url: url, title: entry["title"] as? String, snippet: nil)
                }
                if !sources.isEmpty {
                    return [.details(DirectParsedDetails(
                        summary: nil,
                        sources: deduplicateSources(sources),
                        searchQueries: state.collectedQueries.isEmpty ? nil : state.collectedQueries,
                        contextTokens: nil
                    ))]
                }
            }
        case "content_block_delta":
            guard let delta = obj["delta"] as? [String: Any],
                  let deltaType = delta["type"] as? String else { return [] }
            if deltaType == "text_delta", let text = delta["text"] as? String, !text.isEmpty {
                return [.delta(text)]
            }
            if deltaType == "thinking_delta", let thinking = delta["thinking"] as? String, !thinking.isEmpty {
                return [.thinking(thinking)]
            }
            if deltaType == "citations_delta",
               let citation = delta["citation"] as? [String: Any],
               let rawURL = citation["url"] as? String,
               let url = validWebURL(rawURL) {
                return [.details(DirectParsedDetails(
                    summary: nil,
                    sources: [DirectWebSource(url: url, title: citation["title"] as? String, snippet: nil)],
                    searchQueries: nil,
                    contextTokens: nil
                ))]
            }
        case "message_delta":
            if let usage = obj["usage"] as? [String: Any] {
                let outTok = (usage["output_tokens"] as? Int) ?? 0
                let inTok = (usage["input_tokens"] as? Int) ?? 0
                if outTok + inTok > 0 {
                    return [.details(DirectParsedDetails(summary: nil, sources: nil, searchQueries: nil, contextTokens: outTok + inTok))]
                }
            }
        case "message_stop":
            return [.done]
        case "error":
            let errMsg = extractErrorMessage(from: data)
            throw DirectChatError.serverError(errMsg.isEmpty ? "Anthropic 返回错误" : errMsg)
        default:
            break
        }
        return []
    }

    static func parseGeminiSSEData(_ payload: String, state: inout DirectSSEStreamState) throws -> [DirectParsedEvent] {
        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        state.usage.capture(obj)
        if let errObj = obj["error"] as? [String: Any],
           let msg = errObj["message"] as? String, !msg.isEmpty {
            throw DirectChatError.serverError(msg)
        }
        var out: [DirectParsedEvent] = []
        var sources: [DirectWebSource] = []

        if let candidates = obj["candidates"] as? [[String: Any]], let first = candidates.first {
            if let content = first["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for part in parts {
                    guard let text = part["text"] as? String, !text.isEmpty else { continue }
                    if part["thought"] as? Bool == true {
                        out.append(.thinking(text))
                    } else {
                        out.append(.delta(text))
                    }
                }
            }
            if let grounding = first["groundingMetadata"] as? [String: Any] {
                if let queries = grounding["webSearchQueries"] as? [String] {
                    for q in queries where !q.isEmpty && !state.collectedQueries.contains(q) {
                        state.collectedQueries.append(q)
                    }
                }
                if let chunks = grounding["groundingChunks"] as? [[String: Any]] {
                    for chunk in chunks {
                        if let web = chunk["web"] as? [String: Any],
                           let rawURI = web["uri"] as? String,
                           let url = validWebURL(rawURI) {
                            sources.append(DirectWebSource(url: url, title: web["title"] as? String, snippet: nil))
                        }
                    }
                }
            }
        }

        let tokens = extractTokenCount(from: obj["usageMetadata"] as? [String: Any], keys: ["totalTokenCount"])
        if !sources.isEmpty || !state.collectedQueries.isEmpty || tokens != nil {
            out.append(.details(DirectParsedDetails(
                summary: nil,
                sources: sources.isEmpty ? nil : deduplicateSources(sources),
                searchQueries: state.collectedQueries.isEmpty ? nil : state.collectedQueries,
                contextTokens: tokens
            )))
        }
        return out
    }

    static func parseDuckDuckGoHTML(_ htmlText: String, maxResults: Int = 5) -> [DirectWebSource] {
        let pattern = #"<a[^>]*class="[^"]*result__a[^"]*"[^>]*href="([^"]+)"[^>]*>(.*?)</a>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return []
        }
        let nsRange = NSRange(htmlText.startIndex..<htmlText.endIndex, in: htmlText)
        let matches = regex.matches(in: htmlText, range: nsRange)
        let snippetRegex = try? NSRegularExpression(
            pattern: #"<a[^>]*class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</a>|<div[^>]*class="[^"]*result__snippet[^"]*"[^>]*>(.*?)</div>"#,
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
        let snippets = snippetRegex?.matches(in: htmlText, range: nsRange) ?? []

        var results: [DirectWebSource] = []
        var seen = Set<URL>()
        for (idx, match) in matches.enumerated() {
            guard match.numberOfRanges >= 3,
                  let hrefRange = Range(match.range(at: 1), in: htmlText),
                  let titleRange = Range(match.range(at: 2), in: htmlText) else { continue }
            let rawHref = decodeHTMLEntities(String(htmlText[hrefRange]))
            guard let url = resolveDuckDuckGoHref(rawHref), seen.insert(url).inserted else { continue }
            let title = stripHTMLTags(decodeHTMLEntities(String(htmlText[titleRange])))
                .trimmingCharacters(in: .whitespacesAndNewlines)

            var snippetText: String? = nil
            if idx < snippets.count {
                let sMatch = snippets[idx]
                for group in 1..<sMatch.numberOfRanges {
                    if let r = Range(sMatch.range(at: group), in: htmlText) {
                        let cleaned = stripHTMLTags(decodeHTMLEntities(String(htmlText[r])))
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty {
                            snippetText = cleaned
                            break
                        }
                    }
                }
            }
            results.append(DirectWebSource(url: url, title: title.isEmpty ? nil : title, snippet: snippetText))
            if results.count >= maxResults { break }
        }
        return results
    }

    // MARK: - Private Parser Utilities

    private static func resolveDuckDuckGoHref(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        if let comps = URLComponents(string: normalized),
           let uddg = comps.queryItems?.first(where: { $0.name == "uddg" })?.value {
            if let decoded = validWebURL(uddg) {
                return decoded
            }
        }
        if normalized.contains("duckduckgo.com/y.js") { return nil }
        return validWebURL(normalized)
    }

    private static func extractOpenAIAnnotations(_ raw: Any?) -> [DirectWebSource] {
        guard let list = raw as? [[String: Any]] else { return [] }
        var out: [DirectWebSource] = []
        for item in list {
            if let urlCitation = item["url_citation"] as? [String: Any],
               let rawURL = urlCitation["url"] as? String,
               let url = validWebURL(rawURL) {
                out.append(DirectWebSource(url: url, title: urlCitation["title"] as? String, snippet: nil))
            } else if let rawURL = item["url"] as? String,
                      let url = validWebURL(rawURL) {
                out.append(DirectWebSource(url: url, title: item["title"] as? String, snippet: nil))
            }
        }
        return out
    }

    private static func validWebURL(_ raw: String) -> URL? {
        guard let url = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return nil
        }
        return url
    }

    private static func extractTokenCount(from usage: [String: Any]?, keys: [String]) -> Int? {
        guard let usage else { return nil }
        for key in keys {
            if let num = usage[key] as? Int, num > 0 { return num }
            if let num = usage[key] as? Double, num > 0 { return Int(num) }
        }
        return nil
    }

    private static func deduplicateSources(_ sources: [DirectWebSource]) -> [DirectWebSource] {
        var seen = Set<URL>()
        return sources.filter { seen.insert($0.url).inserted }
    }

    private static func stripHTMLTags(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    private static func decodeHTMLEntities(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}

// MARK: - Client-Side Search Fallback (Tavily & DuckDuckGo)

enum DirectWebSearcher {
    static func sanitizedQuery(_ raw: String) -> String {
        let strippedCode = raw.replacingOccurrences(
            of: #"```[\s\S]*?```"#,
            with: " ",
            options: .regularExpression
        )
        let collapsed = strippedCode
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(collapsed.prefix(200))
    }

    static func search(query: String, tavilyKey: String, mode: DirectWebSearchMode) async -> [DirectWebSource] {
        let trimmedQuery = sanitizedQuery(query)
        guard !trimmedQuery.isEmpty else { return [] }
        let trimmedTavily = tavilyKey.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTavily.isEmpty, mode == .tavily || mode == .auto {
            if let results = try? await searchTavily(query: trimmedQuery, apiKey: trimmedTavily), !results.isEmpty {
                return results
            }
        }
        guard mode == .auto else { return [] }
        return (try? await searchDuckDuckGo(query: trimmedQuery)) ?? []
    }

    static func formatSearchContextBlock(query: String, sources: [DirectWebSource]) -> String {
        guard !sources.isEmpty else { return "" }
        let lines = sources.enumerated().map { idx, src in
            let title = src.title ?? src.url.host ?? src.url.absoluteString
            let snippetPart = (src.snippet ?? "").isEmpty ? "" : "\n  摘要：\(src.snippet!)"
            return "[\(idx + 1)] \(title)\n  URL：\(src.url.absoluteString)\(snippetPart)"
        }
        return """
        [联网检索参考资料]（查询：\(query)）
        请结合以下最新检索结果回答，并在需要处自然标注引用来源链接；若信息仍不足请如实说明：
        \(lines.joined(separator: "\n"))
        """
    }

    private static func searchTavily(query: String, apiKey: String) async throws -> [DirectWebSource] {
        guard let url = URL(string: "https://api.tavily.com/search") else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "api_key": apiKey,
            "query": query,
            "search_depth": "basic",
            "max_results": 5,
            "include_answer": false,
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await directEphemeralSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else {
            return []
        }
        return results.compactMap { item in
            guard let rawURL = item["url"] as? String, let u = URL(string: rawURL) else { return nil }
            let snippet = (item["content"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return DirectWebSource(url: u, title: item["title"] as? String, snippet: snippet)
        }
    }

    private static func searchDuckDuckGo(query: String) async throws -> [DirectWebSource] {
        var comps = URLComponents(string: "https://html.duckduckgo.com/html/")
        comps?.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps?.url else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpMethod = "GET"
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148", forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let (data, response) = try await directEphemeralSession.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return []
        }
        return DirectChatParsers.parseDuckDuckGoHTML(html, maxResults: 5)
    }
}

// MARK: - Direct Chat Transport Client

enum DirectChatClient {
    struct HealthSummary: Sendable {
        let ok: Bool
        let model: String?
        let titleUpdates: Bool
    }

    static func health(config: DirectChatConfig? = nil) async -> Result<HealthSummary, Error> {
        let cfg = config ?? DirectChatSettings.currentConfig
        let trimmedKey = cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedModel = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else { return .failure(DirectChatError.missingAPIKey) }
        guard !trimmedModel.isEmpty else { return .failure(DirectChatError.missingModel) }

        do {
            let modelsURL = try DirectChatURLHelper.resolveModelsEndpoint(protocol: cfg.providerProtocol, baseURL: cfg.baseURL)
            var request = URLRequest(url: modelsURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
            request.httpMethod = "GET"
            applyAuthHeaders(to: &request, config: cfg)
            let (data, response) = try await directEphemeralSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DirectChatError.invalidResponse
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                throw DirectChatError.httpStatus(http.statusCode, DirectChatParsers.extractErrorMessage(from: data))
            }
            if (200..<300).contains(http.statusCode) {
                return .success(HealthSummary(ok: true, model: trimmedModel, titleUpdates: true))
            }
            // 模型目录不可用时保持未知，不自动发送可能计费的生成请求。
            if http.statusCode == 404 || http.statusCode == 405 {
                throw DirectChatError.httpStatus(http.statusCode, "该接口不支持模型目录，未自动测试生成。")
            }
            throw DirectChatError.httpStatus(http.statusCode, DirectChatParsers.extractErrorMessage(from: data))
        } catch {
            return .failure(error)
        }
    }

    static func generateTitle(question: String, reply: String, config: DirectChatConfig? = nil) async -> String? {
        let cfg = config ?? DirectChatSettings.currentConfig
        guard !cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !cfg.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let exchange: [String: String] = [
            "question": String(question.prefix(800)),
            "reply": String(reply.prefix(1200)),
        ]
        guard let jsonData = try? JSONSerialization.data(withJSONObject: exchange),
              let encoded = String(data: jsonData, encoding: .utf8) else {
            return nil
        }
        let prompt = """
        给下方对话拟一个简洁具体的标题，跟随用户提问的语言。最多 24 个字符。
        只输出标题，不带引号、前缀或 Markdown。
        \(encoded)
        """
        do {
            let rawTitle = try await singleCompletionText(prompt: prompt, config: cfg, timeout: 12)
            let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'“”‘’#`*"))
            let firstLine = rawTitle?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
            let cleaned = firstLine.trimmingCharacters(in: trimSet)
            return cleaned.isEmpty ? nil : String(cleaned.prefix(24))
        } catch {
            return nil
        }
    }

    static func streamCompletion(
        history: [(role: String, content: String)],
        userMessage: String,
        attachments: [ClaudeChatAttachment] = [],
        systemPrompt: String?,
        thinking: String,
        webSearch: Bool,
        incognito: Bool = false,
        config: DirectChatConfig? = nil
    ) -> AsyncThrowingStream<DirectParsedEvent, Error> {
        let cfg = config ?? DirectChatSettings.currentConfig
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard DirectChatURLHelper.normalizedBaseURL(cfg.baseURL).isEmpty == false else {
                        throw DirectChatError.notConfigured
                    }
                    guard !cfg.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw DirectChatError.missingModel
                    }
                    guard !cfg.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw DirectChatError.missingAPIKey
                    }

                    var effectiveSystemPrompt = systemPrompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let nativeSearchSupported = DirectChatURLHelper.supportsNativeWebSearch(
                        protocol: cfg.providerProtocol,
                        baseURL: cfg.baseURL
                    )
                    let shouldRunClientSearch = !incognito
                        && webSearch
                        && cfg.webSearchMode != .off
                        && (cfg.webSearchMode == .tavily || (cfg.webSearchMode == .auto && !nativeSearchSupported))

                    if shouldRunClientSearch {
                        let searchQuery = DirectWebSearcher.sanitizedQuery(userMessage)
                        let found = await DirectWebSearcher.search(
                            query: searchQuery,
                            tavilyKey: cfg.tavilyKey,
                            mode: cfg.webSearchMode
                        )
                        if !found.isEmpty {
                            continuation.yield(.details(DirectParsedDetails(
                                summary: nil,
                                sources: found,
                                searchQueries: searchQuery.isEmpty ? nil : [searchQuery],
                                contextTokens: nil
                            )))
                            let searchContext = DirectWebSearcher.formatSearchContextBlock(query: searchQuery, sources: found)
                            effectiveSystemPrompt = effectiveSystemPrompt.isEmpty
                                ? searchContext
                                : "\(effectiveSystemPrompt)\n\n\(searchContext)"
                        }
                    }

                    var useOpenAIResponses = cfg.providerProtocol == .openAICompatible
                        && webSearch
                        && (cfg.webSearchMode == .auto || cfg.webSearchMode == .nativeOnly)
                        && DirectChatURLHelper.isOfficialOpenAIHost(cfg.baseURL)

                    do {
                        try await executeStream(
                            cfg: cfg,
                            history: history,
                            userMessage: userMessage,
                            attachments: attachments,
                            systemPrompt: effectiveSystemPrompt.isEmpty ? nil : effectiveSystemPrompt,
                            thinking: thinking,
                            webSearch: webSearch,
                            useOpenAIResponses: useOpenAIResponses,
                            continuation: continuation
                        )
                    } catch DirectChatError.httpStatus(let code, _) where useOpenAIResponses && (code == 400 || code == 404 || code == 405) {
                        useOpenAIResponses = false
                        if !incognito && webSearch && cfg.webSearchMode == .auto && shouldRunClientSearch == false {
                            let searchQuery = DirectWebSearcher.sanitizedQuery(userMessage)
                            let found = await DirectWebSearcher.search(
                                query: searchQuery,
                                tavilyKey: cfg.tavilyKey,
                                mode: .auto
                            )
                            if !found.isEmpty {
                                continuation.yield(.details(DirectParsedDetails(
                                    summary: nil,
                                    sources: found,
                                    searchQueries: searchQuery.isEmpty ? nil : [searchQuery],
                                    contextTokens: nil
                                )))
                                let searchContext = DirectWebSearcher.formatSearchContextBlock(query: searchQuery, sources: found)
                                effectiveSystemPrompt = effectiveSystemPrompt.isEmpty
                                    ? searchContext
                                    : "\(effectiveSystemPrompt)\n\n\(searchContext)"
                            }
                        }
                        try await executeStream(
                            cfg: cfg,
                            history: history,
                            userMessage: userMessage,
                            attachments: attachments,
                            systemPrompt: effectiveSystemPrompt.isEmpty ? nil : effectiveSystemPrompt,
                            thinking: thinking,
                            webSearch: webSearch,
                            useOpenAIResponses: false,
                            continuation: continuation
                        )
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    // MARK: - Request Builders & Stream Runner

    private static func executeStream(
        cfg: DirectChatConfig,
        history: [(role: String, content: String)],
        userMessage: String,
        attachments: [ClaudeChatAttachment] = [],
        systemPrompt: String?,
        thinking: String,
        webSearch: Bool,
        useOpenAIResponses: Bool,
        continuation: AsyncThrowingStream<DirectParsedEvent, Error>.Continuation
    ) async throws {
        let url = try DirectChatURLHelper.resolveEndpoint(
            protocol: cfg.providerProtocol,
            baseURL: cfg.baseURL,
            model: cfg.model,
            useOpenAIResponses: useOpenAIResponses,
            stream: true
        )
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        applyAuthHeaders(to: &request, config: cfg)

        let bodyObj = buildPayload(
            cfg: cfg,
            history: history,
            userMessage: userMessage,
            attachments: attachments,
            systemPrompt: systemPrompt,
            thinking: thinking,
            webSearch: webSearch,
            useOpenAIResponses: useOpenAIResponses,
            stream: true
        )
        request.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (bytes, response) = try await directEphemeralSession.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DirectChatError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            var errData = Data()
            for try await b in bytes {
                errData.append(b)
                if errData.count >= 4096 { break }
            }
            throw DirectChatError.httpStatus(http.statusCode, DirectChatParsers.extractErrorMessage(from: errData))
        }

        var state = DirectSSEStreamState()
        let presetID = DirectChatSettings.presetID
        var completed = false
        defer {
            let usage = state.usage
            let finished = completed
            Task { @MainActor in
                await DirectChatUsageStore.shared.record(usage, config: cfg, presetID: presetID, completed: finished)
            }
        }
        var sentDone = false
        for try await rawLine in bytes.lines {
            if Task.isCancelled { break }
            let events = try DirectChatParsers.parseSSEFrameLine(
                rawLine,
                protocol: cfg.providerProtocol,
                useOpenAIResponses: useOpenAIResponses,
                state: &state
            )
            for event in events {
                if case .done = event { sentDone = true }
                continuation.yield(event)
            }
            if sentDone { break }
        }
        completed = !Task.isCancelled
        if !sentDone && completed {
            continuation.yield(.done)
        }
    }

    private static func composedUserText(
        _ userMessage: String,
        attachments: [ClaudeChatAttachment],
        nativePDFSupported: Bool
    ) -> String {
        var sections: [String] = []
        let trimmed = userMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            sections.append(trimmed)
        }
        for attachment in attachments where !attachment.isImage {
            if nativePDFSupported && attachment.isPDF && attachment.dataBase64 != nil {
                continue
            }
            if let text = attachment.textContent, !text.isEmpty {
                sections.append("【附件：\(attachment.name)】\n\(text)")
            } else {
                sections.append("【附件：\(attachment.name)（\(attachment.mimeType)，\(attachment.formattedSize)）】")
            }
        }
        if sections.isEmpty && !attachments.isEmpty {
            return "请结合附件内容回答。"
        }
        return sections.joined(separator: "\n\n")
    }

    private static func buildPayload(
        cfg: DirectChatConfig,
        history: [(role: String, content: String)],
        userMessage: String,
        attachments: [ClaudeChatAttachment] = [],
        systemPrompt: String?,
        thinking: String,
        webSearch: Bool,
        useOpenAIResponses: Bool,
        stream: Bool
    ) -> [String: Any] {
        let modelID = cfg.model.trimmingCharacters(in: .whitespacesAndNewlines)
        let enableNativeSearch = webSearch && (cfg.webSearchMode == .auto || cfg.webSearchMode == .nativeOnly)

        switch cfg.providerProtocol {
        case .openAICompatible:
            if useOpenAIResponses {
                var inputItems: [[String: Any]] = history.compactMap { entry in
                    let content = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !content.isEmpty else { return nil }
                    return ["role": entry.role == "assistant" ? "assistant" : "user", "content": content]
                }
                if attachments.isEmpty {
                    inputItems.append(["role": "user", "content": userMessage])
                } else {
                    var parts: [[String: Any]] = []
                    let textBody = composedUserText(userMessage, attachments: attachments, nativePDFSupported: true)
                    if !textBody.isEmpty {
                        parts.append(["type": "input_text", "text": textBody])
                    }
                    for att in attachments {
                        guard let b64 = att.dataBase64, !b64.isEmpty else { continue }
                        if att.isImage {
                            parts.append([
                                "type": "input_image",
                                "image_url": "data:\(att.mimeType);base64,\(b64)",
                            ])
                        } else if att.isPDF {
                            parts.append([
                                "type": "input_file",
                                "filename": att.name,
                                "file_data": "data:application/pdf;base64,\(b64)",
                            ])
                        }
                    }
                    inputItems.append(["role": "user", "content": parts])
                }
                var body: [String: Any] = [
                    "model": modelID,
                    "input": inputItems,
                    "stream": stream,
                ]
                if let systemPrompt, !systemPrompt.isEmpty {
                    body["instructions"] = systemPrompt
                }
                if enableNativeSearch {
                    body["tools"] = [["type": "web_search_preview"]]
                }
                if supportsOpenAIReasoningParam(modelID), thinking != "off" {
                    body["reasoning"] = ["effort": thinking == "low" ? "low" : "high", "summary": "auto"]
                }
                return body
            }

            var messages: [[String: Any]] = []
            if let systemPrompt, !systemPrompt.isEmpty {
                messages.append(["role": "system", "content": systemPrompt])
            }
            for entry in history {
                let content = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !content.isEmpty else { continue }
                messages.append(["role": entry.role == "assistant" ? "assistant" : "user", "content": content])
            }
            if attachments.isEmpty {
                messages.append(["role": "user", "content": userMessage])
            } else {
                var parts: [[String: Any]] = []
                let textBody = composedUserText(userMessage, attachments: attachments, nativePDFSupported: false)
                if !textBody.isEmpty {
                    parts.append(["type": "text", "text": textBody])
                }
                for att in attachments where att.isImage {
                    guard let b64 = att.dataBase64, !b64.isEmpty else { continue }
                    parts.append([
                        "type": "image_url",
                        "image_url": ["url": "data:\(att.mimeType);base64,\(b64)"],
                    ])
                }
                messages.append(["role": "user", "content": parts])
            }

            var body: [String: Any] = [
                "model": modelID,
                "messages": messages,
                "stream": stream,
            ]
            if stream && (DirectChatURLHelper.isOfficialOpenAIHost(cfg.baseURL)
                          || DirectChatURLHelper.isOpenRouterHost(cfg.baseURL)) {
                body["stream_options"] = ["include_usage": true]
            }
            if enableNativeSearch && DirectChatURLHelper.isOpenRouterHost(cfg.baseURL) {
                body["plugins"] = [["id": "web"]]
            }
            if supportsOpenAIReasoningParam(modelID), thinking != "off" {
                body["reasoning_effort"] = thinking == "low" ? "low" : "high"
            }
            return body

        case .anthropic:
            var messages: [[String: Any]]
            if attachments.isEmpty {
                let merged = normalizedAlternatingHistory(history, userMessage: userMessage, assistantRole: "assistant")
                messages = merged.map { ["role": $0.role, "content": $0.content] }
            } else {
                let prior = normalizedAlternatingHistory(history, userMessage: nil, assistantRole: "assistant")
                messages = prior.map { ["role": $0.role, "content": $0.content] }
                var blocks: [[String: Any]] = []
                let supportedImageMimes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]
                for att in attachments {
                    guard let b64 = att.dataBase64, !b64.isEmpty else { continue }
                    if att.isImage {
                        let mediaType = supportedImageMimes.contains(att.mimeType.lowercased()) ? att.mimeType.lowercased() : "image/jpeg"
                        blocks.append([
                            "type": "image",
                            "source": ["type": "base64", "media_type": mediaType, "data": b64],
                        ])
                    } else if att.isPDF {
                        blocks.append([
                            "type": "document",
                            "source": ["type": "base64", "media_type": "application/pdf", "data": b64],
                        ])
                    }
                }
                let textBody = composedUserText(userMessage, attachments: attachments, nativePDFSupported: true)
                if !textBody.isEmpty {
                    blocks.append(["type": "text", "text": textBody])
                }
                if let last = messages.last, (last["role"] as? String) == "user",
                   let prevText = last["content"] as? String {
                    blocks.insert(["type": "text", "text": prevText], at: 0)
                    messages[messages.count - 1] = ["role": "user", "content": blocks]
                } else {
                    messages.append(["role": "user", "content": blocks])
                }
            }

            var body: [String: Any] = [
                "model": modelID,
                "messages": messages,
                "stream": stream,
                "max_tokens": 8192,
            ]
            if let systemPrompt, !systemPrompt.isEmpty {
                body["system"] = systemPrompt
            }
            if enableNativeSearch {
                body["tools"] = [["type": "web_search_20250305", "name": "web_search", "max_uses": 5]]
            }
            if supportsAnthropicThinking(modelID), thinking != "off" {
                let budget: Int
                switch thinking {
                case "low": budget = 2048
                case "high": budget = 6144
                case "max": budget = 10240
                default: budget = 2048
                }
                body["max_tokens"] = max(16384, budget + 4096)
                body["thinking"] = ["type": "enabled", "budget_tokens": budget]
            }
            return body

        case .gemini:
            var contents: [[String: Any]]
            if attachments.isEmpty {
                let merged = normalizedAlternatingHistory(history, userMessage: userMessage, assistantRole: "model")
                contents = merged.map {
                    ["role": $0.role, "parts": [["text": $0.content]]]
                }
            } else {
                let prior = normalizedAlternatingHistory(history, userMessage: nil, assistantRole: "model")
                contents = prior.map {
                    ["role": $0.role, "parts": [["text": $0.content]]]
                }
                var parts: [[String: Any]] = []
                for att in attachments {
                    guard let b64 = att.dataBase64, !b64.isEmpty else { continue }
                    if att.isImage || att.isPDF {
                        parts.append([
                            "inline_data": [
                                "mime_type": att.isPDF ? "application/pdf" : att.mimeType,
                                "data": b64,
                            ],
                        ])
                    }
                }
                let textBody = composedUserText(userMessage, attachments: attachments, nativePDFSupported: true)
                if !textBody.isEmpty {
                    parts.append(["text": textBody])
                }
                if let last = contents.last, (last["role"] as? String) == "user",
                   var prevParts = last["parts"] as? [[String: Any]] {
                    prevParts.append(contentsOf: parts)
                    contents[contents.count - 1] = ["role": "user", "parts": prevParts]
                } else {
                    contents.append(["role": "user", "parts": parts])
                }
            }

            var body: [String: Any] = ["contents": contents]
            if let systemPrompt, !systemPrompt.isEmpty {
                body["systemInstruction"] = ["parts": [["text": systemPrompt]]]
            }
            if enableNativeSearch {
                body["tools"] = [["google_search": [String: Any]()]]
            }
            if supportsGeminiThinking(modelID) {
                let lowerModel = modelID.lowercased()
                let budget: Int?
                switch thinking {
                case "off":
                    budget = (lowerModel.contains("flash") || lowerModel.contains("lite")) ? 0 : nil
                case "low": budget = 2048
                case "high": budget = 8192
                case "max": budget = 24576
                default: budget = 2048
                }
                if let budget {
                    body["generationConfig"] = ["thinkingConfig": ["thinkingBudget": budget]]
                }
            }
            return body
        }
    }

    private static func normalizedAlternatingHistory(
        _ history: [(role: String, content: String)],
        userMessage: String?,
        assistantRole: String
    ) -> [(role: String, content: String)] {
        var result: [(role: String, content: String)] = []
        var allEntries = history
        if let userMessage {
            allEntries.append((role: "user", content: userMessage))
        }
        for entry in allEntries {
            let content = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !content.isEmpty else { continue }
            let role = entry.role == "assistant" ? assistantRole : "user"
            if let last = result.last, last.role == role {
                result[result.count - 1].content += "\n\n" + content
            } else {
                result.append((role: role, content: content))
            }
        }
        return result
    }

    private static func singleCompletionText(
        prompt: String,
        config: DirectChatConfig,
        timeout: TimeInterval,
        maxTokens: Int = 64
    ) async throws -> String? {
        let url = try DirectChatURLHelper.resolveEndpoint(
            protocol: config.providerProtocol,
            baseURL: config.baseURL,
            model: config.model,
            useOpenAIResponses: false,
            stream: false
        )
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request, config: config)

        var body = buildPayload(
            cfg: config,
            history: [],
            userMessage: prompt,
            systemPrompt: nil,
            thinking: "off",
            webSearch: false,
            useOpenAIResponses: false,
            stream: false
        )
        if config.providerProtocol == .openAICompatible && supportsOpenAIReasoningParam(config.model) {
            body["max_completion_tokens"] = max(maxTokens, 512)
            body["reasoning_effort"] = "low"
        } else if config.providerProtocol == .openAICompatible && isOtherReasoningModel(config.model) {
            body["max_tokens"] = max(maxTokens, 512)
        } else if config.providerProtocol != .gemini {
            body["max_tokens"] = maxTokens
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await directEphemeralSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DirectChatError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw DirectChatError.httpStatus(http.statusCode, DirectChatParsers.extractErrorMessage(from: data))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var usage = DirectChatTokenUsage()
        usage.capture(obj)
        await DirectChatUsageStore.shared.record(usage, config: config, presetID: DirectChatSettings.presetID, completed: true)
        switch config.providerProtocol {
        case .openAICompatible:
            if let choices = obj["choices"] as? [[String: Any]],
               let msg = choices.first?["message"] as? [String: Any],
               let content = msg["content"] as? String {
                return content
            }
        case .anthropic:
            if let content = obj["content"] as? [[String: Any]] {
                let text = content.compactMap { $0["text"] as? String }.joined()
                return text.isEmpty ? nil : text
            }
        case .gemini:
            if let candidates = obj["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                let text = parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
                return text.isEmpty ? nil : text
            }
        }
        return nil
    }

    private static func applyAuthHeaders(to request: inout URLRequest, config: DirectChatConfig) {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
        switch config.providerProtocol {
        case .openAICompatible:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            if DirectChatURLHelper.isOpenRouterHost(config.baseURL) {
                request.setValue("TokenBoard", forHTTPHeaderField: "X-Title")
            }
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
    }

    private static func supportsOpenAIReasoningParam(_ model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let tail = lower.split(separator: "/").last.map(String.init) ?? lower
        return tail == "o1" || tail.hasPrefix("o1-")
            || tail == "o3" || tail.hasPrefix("o3-")
            || tail == "o4" || tail.hasPrefix("o4-")
            || tail.contains("gpt-5")
    }

    private static func isOtherReasoningModel(_ model: String) -> Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("deepseek-reasoner")
            || lower.contains("deepseek-r1")
            || lower.contains("qwq")
    }

    private static func supportsAnthropicThinking(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.contains("claude-3-7") || lower.contains("claude-3.7")
            || lower.contains("claude-sonnet-4") || lower.contains("claude-opus-4")
            || lower.contains("claude-haiku-4") || lower.contains("claude-4")
            || lower.contains("claude-5") || lower.contains("sonnet-4")
            || lower.contains("opus-4")
    }

    private static func supportsGeminiThinking(_ model: String) -> Bool {
        let lower = model.lowercased()
        return lower.contains("2.5") || lower.contains("gemini-3") || lower.contains("thinking")
    }
}

import Foundation
import Security

enum T3SettingsError: LocalizedError, Sendable {
    case invalidURL
    case invalidCode
    case keychain

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "T3 地址无效，请填写 Mac 上 T3 的地址（含 http:// 或 https://）。"
        case .invalidCode:
            return "配对码无效或已过期，请在 T3 里重新生成。"
        case .keychain:
            return "钥匙串写入失败，请解锁设备后重试。"
        }
    }
}

/// 一条线路：地址 + 来源。
struct T3Route: Identifiable, Sendable, Equatable {
    enum Origin: String, Sendable {
        case paired
        case discovered
        case manual
    }

    let url: String
    let origin: Origin

    var id: String { url }

    var isLAN: Bool {
        guard let host = URLComponents(string: url)?.host else { return false }
        return ConnectionSettings.isPrivateOrLocalHost(host)
    }

    var kindText: String { isLAN ? "局域网" : "隧道" }
}

/// T3 连接信息：地址放共享偏好，令牌放钥匙串。
enum T3Settings {
    private static let service = "local.tokenboard.t3"
    private static let account = "access-token"
    private static let tokenCacheLock = NSLock()
    private nonisolated(unsafe) static var cachedTokenValue: String?
    private static let baseURLKey = "t3.baseURL"
    private static let routesKey = "t3.routes"
    private static let pairedRoutesKey = "t3.pairedRoutes"
    private static let manualRoutesKey = "t3.manualRoutes"
    private static let removedRoutesKey = "t3.removedRoutes"
    private static let scopesKey = "t3.scopes"
    private static let labelKey = "t3.label"
    private static let environmentKey = "t3.environmentId"
    private static let serverVersionKey = "t3.serverVersion"
    private static let lastGoodURLKey = "t3.lastGoodURL"
    private static let simulatorTokenKey = "simulatorT3Token"

    static var baseURLText: String {
        clean(SharedStorage.preferences.string(forKey: baseURLKey) ?? "") ?? ""
    }

    static var label: String {
        SharedStorage.preferences.string(forKey: labelKey) ?? ""
    }

    static var environmentId: String {
        SharedStorage.preferences.string(forKey: environmentKey) ?? ""
    }

    static var serverVersion: String {
        SharedStorage.preferences.string(forKey: serverVersionKey) ?? ""
    }

    static var hasRemoteRoute: Bool {
        routes.contains { !$0.isLAN }
    }

    static var routeTexts: [String] {
        (SharedStorage.preferences.array(forKey: routesKey) as? [String] ?? []).compactMap(clean)
    }

    private static var pairedRouteTexts: [String] {
        (SharedStorage.preferences.array(forKey: pairedRoutesKey) as? [String] ?? []).compactMap(clean)
    }

    static var manualRouteTexts: [String] {
        (SharedStorage.preferences.array(forKey: manualRoutesKey) as? [String] ?? []).compactMap(clean)
    }

    private static var removedRouteTexts: [String] {
        (SharedStorage.preferences.array(forKey: removedRoutesKey) as? [String] ?? []).compactMap(clean)
    }

    /// 当前令牌拿到的权限范围（配对时由 T3 返回）。
    static var scopes: [String] {
        SharedStorage.preferences.stringArray(forKey: scopesKey) ?? []
    }

    /// 全部线路，按尝试顺序：配对带来 → 自动发现 → 手动添加 → 配对地址。
    static var routes: [T3Route] {
        var seen = Set<String>()
        let removed = Set(removedRouteTexts)
        var result: [T3Route] = []
        func append(_ url: String, _ origin: T3Route.Origin) {
            guard !url.isEmpty, seen.insert(url).inserted else { return }
            // 配对地址是凭据的锚点，永远保留；其余线路允许被用户删掉。
            if origin != .paired, removed.contains(url) { return }
            result.append(T3Route(url: url, origin: origin))
        }
        for url in pairedRouteTexts { append(url, .discovered) }
        for url in routeTexts { append(url, .discovered) }
        for url in manualRouteTexts { append(url, .manual) }
        append(baseURLText, .paired)
        return result
    }

    /// 优先直连局域网，其次用配对时填的主地址。
    static var candidateURLs: [String] {
        routes.map(\.url)
    }

    static var isConfigured: Bool {
        !candidateURLs.isEmpty && (try? token()) != nil
    }

    static func normalizedURL(_ raw: String) throws -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty, !value.contains("://") { value = "http://" + value }
        guard let parsed = URLComponents(string: value), ConnectionSettings.allowed(parsed) else {
            throw T3SettingsError.invalidURL
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func pair(
        baseURL raw: String,
        code rawCode: String,
        routes: [String] = [],
        session: URLSession = .shared
    ) async throws {
        let baseURL = try normalizedURL(raw)
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { throw T3SettingsError.invalidCode }
        guard let url = URL(string: baseURL) else { throw T3SettingsError.invalidURL }

        let descriptor = try await T3Client.fetchDescriptor(baseURL: url, session: session)
        guard descriptor.orchestrationProtocolVersion == T3Client.protocolVersion else {
            throw T3ClientError.unsupportedProtocol(descriptor.orchestrationProtocolVersion)
        }
        let result = try await T3Client.exchangePairingCode(baseURL: url, code: code, session: session)
        try save(
            baseURL: baseURL,
            token: result.token,
            label: descriptor.label ?? "",
            environmentId: descriptor.environmentId,
            routes: routes
        )
        saveScopes(result.scopes)
        if !descriptor.serverVersion.isEmpty {
            saveServerVersion(descriptor.serverVersion)
        }
    }

    static func save(
        baseURL: String,
        token: String,
        label: String,
        environmentId: String,
        routes: [String]
    ) throws {
        let value = try normalizedURL(baseURL)
        let credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard credential.count >= 16 else { throw T3SettingsError.invalidCode }
        try saveToken(credential)
        SharedStorage.preferences.set(value, forKey: baseURLKey)
        SharedStorage.preferences.set(label, forKey: labelKey)
        SharedStorage.preferences.set(environmentId, forKey: environmentKey)
        // 配对带来的线路单独存：T3 连上后会重写自动发现线路，但不会冲掉隧道。
        SharedStorage.preferences.set(routes.compactMap(clean), forKey: pairedRoutesKey)
        SharedStorage.preferences.removeObject(forKey: routesKey)
        // 新配对不继承旧的「已删除线路」，否则新地址可能一连上就被自己屏蔽。
        SharedStorage.preferences.removeObject(forKey: removedRoutesKey)
    }

    static func saveRoutes(_ routes: [String]) {
        let removed = Set(removedRouteTexts)
        SharedStorage.preferences.set(
            routes.compactMap(clean).filter { !removed.contains($0) },
            forKey: routesKey
        )
    }

    static func saveScopes(_ scopes: [String]) {
        SharedStorage.preferences.set(scopes, forKey: scopesKey)
    }

    static func saveServerVersion(_ version: String?) {
        let trimmed = version?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            SharedStorage.preferences.removeObject(forKey: serverVersionKey)
        } else {
            SharedStorage.preferences.set(trimmed, forKey: serverVersionKey)
        }
    }

    /// 手动加一条线路；已存在的地址直接忽略。
    static func addRoute(_ raw: String) throws {
        let value = try normalizedURL(raw)
        guard !routes.contains(where: { $0.url == value }) else { return }
        SharedStorage.preferences.set(manualRouteTexts + [value], forKey: manualRoutesKey)
        SharedStorage.preferences.set(removedRouteTexts.filter { $0 != value }, forKey: removedRoutesKey)
    }

    static func replaceRoute(_ old: String, with raw: String) throws {
        let value = try normalizedURL(raw)
        guard value != old else { return }
        removeRoute(old)
        try addRoute(value)
    }

    static func removeRoute(_ url: String) {
        guard url != baseURLText else { return }
        if manualRouteTexts.contains(url) {
            SharedStorage.preferences.set(manualRouteTexts.filter { $0 != url }, forKey: manualRoutesKey)
        } else {
            SharedStorage.preferences.set(removedRouteTexts + [url], forKey: removedRoutesKey)
        }
    }

    /// 上次连通的地址：热启动直接先试它，不必重新探一遍全部线路。
    static var lastGoodURL: String? {
        get { clean(SharedStorage.preferences.string(forKey: lastGoodURLKey) ?? "") }
        set {
            if let newValue, !newValue.isEmpty {
                SharedStorage.preferences.set(newValue, forKey: lastGoodURLKey)
            } else {
                SharedStorage.preferences.removeObject(forKey: lastGoodURLKey)
            }
        }
    }

    static func sameRoute(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return false }
        let trim = CharacterSet(charactersIn: "/")
        return lhs.trimmingCharacters(in: trim).caseInsensitiveCompare(rhs.trimmingCharacters(in: trim)) == .orderedSame
    }

    static func clear() {
        tokenCacheLock.withLock { cachedTokenValue = nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        for key in [
            baseURLKey, routesKey, pairedRoutesKey, manualRoutesKey, removedRoutesKey, scopesKey,
            labelKey, environmentKey, serverVersionKey, lastGoodURLKey, simulatorTokenKey,
        ] {
            SharedStorage.preferences.removeObject(forKey: key)
        }
        #if !WIDGET_EXTENSION && !TOKENBOARD_SNAPSHOT_CHECKS
        Task { @MainActor in
            T3UsageStore.shared.clear()
        }
        #endif
    }

    static func token() throws -> String {
        if let cached = tokenCacheLock.withLock({ cachedTokenValue }) {
            return cached
        }
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement || status == errSecItemNotFound,
           let value = SharedStorage.preferences.string(forKey: simulatorTokenKey), !value.isEmpty {
            tokenCacheLock.withLock { cachedTokenValue = value }
            return value
        }
        #endif
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw T3SettingsError.keychain
        }
        item.removeAll()
        tokenCacheLock.withLock { cachedTokenValue = value }
        return value
    }

    private static func saveToken(_ token: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            SharedStorage.preferences.set(token, forKey: simulatorTokenKey)
            tokenCacheLock.withLock { cachedTokenValue = token }
            return
        }
        #endif
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw T3SettingsError.keychain }
        } else if status != errSecSuccess {
            throw T3SettingsError.keychain
        }
        tokenCacheLock.withLock { cachedTokenValue = token }
    }

    private static func clean(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !value.isEmpty, let parsed = URLComponents(string: value), ConnectionSettings.allowed(parsed) else {
            return nil
        }
        return value
    }
}

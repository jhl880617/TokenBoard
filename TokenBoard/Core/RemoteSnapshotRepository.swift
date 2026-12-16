import Foundation
import CryptoKit
import Network
import Security
#if !WIDGET_EXTENSION
import WidgetKit
#endif

enum ConnectionRouteMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case lan
    case tailscale
    case tunnel

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: "自动选路"
        case .lan: "局域网"
        case .tailscale: "Tailscale"
        case .tunnel: "自定义隧道"
        }
    }

    var summary: String {
        switch self {
        case .auto: "优先尝试局域网与 Tailscale，未连通时自动回落到公网隧道。"
        case .lan: "同 Wi-Fi 下优先直连 Mac 局域网地址，低延迟不走公网。"
        case .tailscale: "出门通过 Tailscale 内网或 MagicDNS 加密直连 Mac。"
        case .tunnel: "不占 iOS VPN 槽位，直接走 Cloudflare / FRP 等自定义隧道域名。"
        }
    }
}

extension Notification.Name {
    static let tokenboardGatewayPairingCompleted = Notification.Name("tokenboard.gatewayPairingCompleted")
}

struct ConnectionPairingPayload: Codable, Sendable {
    var version: Int?
    var deviceName: String?
    var mode: String?
    var lanUrl: String?
    var lanHostUrl: String?
    var tailscaleUrl: String?
    var tailscaleHostname: String?
    var tunnelUrl: String?
    var token: String?
}

enum ConnectionSettings {
    private static let service = "local.tokenboard.snapshot"
    private static let account = "bearer-token"
    private static let tokenCacheLock = NSLock()
    private nonisolated(unsafe) static var cachedTokenValue: String?
    private nonisolated(unsafe) static var hasSyncedSharedToken = false
    private static let tailscaleService = "local.tokenboard.tailscale"
    private static let tailscaleAccount = "auth-key"
    private static let urlKey = "snapshotURL"
    private static let lanURLKey = "connection.lanURL"
    private static let lanHostURLKey = "connection.lanHostURL"
    private static let tailscaleURLKey = "connection.tailscaleURL"
    private static let tailscaleHostKey = "connection.tailscaleHost"
    private static let tunnelURLKey = "connection.tunnelURL"
    private static let routeModeKey = "connection.routeMode"
    private static let codeDeviceNameKey = "claudeConnectorCodeDeviceName"

    static var urlText: String {
        #if WIDGET_EXTENSION
        return SharedStorage.readSettings().snapshotURL
        #else
        return SharedStorage.preferences.string(forKey: urlKey) ?? ""
        #endif
    }

    static var lanURLText: String {
        #if WIDGET_EXTENSION
        return SharedStorage.readSettings().lanURL
        #else
        return SharedStorage.preferences.string(forKey: lanURLKey) ?? ""
        #endif
    }

    static var lanHostURLText: String {
        #if WIDGET_EXTENSION
        return ""
        #else
        return SharedStorage.preferences.string(forKey: lanHostURLKey) ?? ""
        #endif
    }

    static var tailscaleURLText: String {
        #if WIDGET_EXTENSION
        return SharedStorage.readSettings().tailscaleURL
        #else
        return SharedStorage.preferences.string(forKey: tailscaleURLKey) ?? ""
        #endif
    }

    static var tailscaleHostname: String {
        SharedStorage.preferences.string(forKey: tailscaleHostKey) ?? ""
    }

    static var tunnelURLText: String {
        #if WIDGET_EXTENSION
        let explicit = SharedStorage.readSettings().tunnelURL
        #else
        let explicit = SharedStorage.preferences.string(forKey: tunnelURLKey) ?? ""
        #endif
        if !explicit.isEmpty { return explicit }
        let legacy = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = URLComponents(string: legacy), parsed.scheme?.lowercased() == "https",
           let host = parsed.host?.lowercased(), !host.hasSuffix(".ts.net"), !isPrivateOrLocalHost(host) {
            return legacy
        }
        return ""
    }

    static var routeMode: ConnectionRouteMode {
        get {
            #if WIDGET_EXTENSION
            let raw = SharedStorage.readSettings().routeMode
            #else
            let raw = SharedStorage.preferences.string(forKey: routeModeKey) ?? ConnectionRouteMode.auto.rawValue
            #endif
            return ConnectionRouteMode(rawValue: raw) ?? .auto
        }
        set {
            SharedStorage.preferences.set(newValue.rawValue, forKey: routeModeKey)
            try? SharedStorage.publishSettings()
        }
    }

    static var preferLANWhenAvailable: Bool {
        get {
            #if WIDGET_EXTENSION
            return SharedStorage.readSettings().preferLANWhenAvailable
            #else
            return SharedStorage.preferences.object(forKey: "connection.preferLAN") as? Bool ?? true
            #endif
        }
        set {
            SharedStorage.preferences.set(newValue, forKey: "connection.preferLAN")
            try? SharedStorage.publishSettings()
        }
    }

    static var configured: Bool {
        !resolvedCandidateURLs().isEmpty && (try? token()) != nil
    }

    static func allowed(_ parsed: URLComponents) -> Bool {
        guard let host = parsed.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              parsed.user == nil,
              parsed.password == nil,
              parsed.query == nil,
              parsed.fragment == nil,
              let scheme = parsed.scheme?.lowercased() else { return false }
        if scheme == "https" { return true }
        guard scheme == "http" else { return false }
        return isPrivateOrLocalHost(host)
    }

    static func isPrivateOrLocalHost(_ host: String) -> Bool {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if lower == "127.0.0.1" || lower == "::1" || lower == "localhost" || lower.hasSuffix(".local") {
            return true
        }
        let octets = lower.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
            return false
        }
        let (a, b) = (octets[0], octets[1])
        if a == 10 || a == 127 { return true }
        if a == 192 && b == 168 { return true }
        if a == 172 && (16...31).contains(b) { return true }
        // Tailscale CGNAT address space: 100.64.0.0/10
        if a == 100 && (64...127).contains(b) { return true }
        return false
    }

    static func resolvedCandidateURLs() -> [String] {
        let lanHost = cleanValidURL(lanHostURLText)
        let lan = cleanValidURL(lanURLText)
        let tailscale = cleanValidURL(tailscaleURLText)
        let tunnel = cleanValidURL(tunnelURLText)
        let primary = cleanValidURL(urlText)

        // 一律自动优选：局域网（.local 与局域网 IP 并行探测）→ Tailscale → 隧道 → 旧地址。
        let rawList: [String?] = [lanHost, lan, tailscale, tunnel, primary]

        var seen = Set<String>()
        return rawList.compactMap { candidate in
            guard let candidate, !candidate.isEmpty, seen.insert(candidate).inserted else { return nil }
            return candidate
        }
    }

    static func routeLabel(for urlString: String) -> String {
        let trimmed = cleanValidURL(urlString) ?? urlString
        if trimmed == cleanValidURL(lanURLText) || trimmed == cleanValidURL(lanHostURLText) { return "局域网" }
        if trimmed == cleanValidURL(tailscaleURLText) { return "Tailscale" }
        if trimmed == cleanValidURL(tunnelURLText) { return "隧道" }
        if let parsed = URLComponents(string: trimmed), let host = parsed.host?.lowercased() {
            if host.hasSuffix(".ts.net") || isTailscaleCGNATHost(host) { return "Tailscale" }
            if isPrivateOrLocalHost(host) { return "局域网" }
            return "隧道"
        }
        return "网关"
    }

    private static func isTailscaleCGNATHost(_ host: String) -> Bool {
        let octets = host.split(separator: ".").compactMap { Int($0) }
        return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
    }

    private static func cleanValidURL(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !value.isEmpty,
              let parsed = URLComponents(string: value),
              allowed(parsed) else { return nil }
        return value
    }

    /// 小组件读取共享钥匙串失败时的提示，保存后由设置页展示（不静默吞掉）。
    static var sharedStoreWarning: String? {
        guard let text = SharedStorage.preferences.string(forKey: sharedWarningKey), !text.isEmpty else { return nil }
        return text
    }

    private static let sharedWarningKey = "connection.sharedKeychainWarning"

    private static func recordSharedStore(warning: String?) {
        SharedStorage.preferences.set(warning ?? "", forKey: sharedWarningKey)
    }

    static func save(url: String, token: String) throws {
        let value = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let credential = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URLComponents(string: value), allowed(parsed), credential.count >= 32 else { throw ConnectionError.invalid }
        try saveToken(credential, simulatorTest: parsed.scheme?.lowercased() == "http" && isPrivateOrLocalHost(parsed.host ?? ""))
        var warning: String?
        var sharedOK = (try? saveSharedToken(credential)) != nil
        if !sharedOK {
            // 设备刚解锁 / 首次写入时可能瞬时失败，重试一次再判定。
            sharedOK = (try? saveSharedToken(credential)) != nil
        }
        if !sharedOK {
            warning = "小组件拿不到访问令牌（共享钥匙串写入失败），小组件会显示离线；解锁设备后重新保存可修复。"
        }
        SharedStorage.preferences.set(value, forKey: urlKey)
        do {
            try SharedStorage.publishSettings()
        } catch {
            warning = warning ?? "小组件设置未能同步（共享钥匙串写入失败），小组件可能显示旧配置。"
        }
        recordSharedStore(warning: warning)
    }

    static func saveRoutes(
        mode: ConnectionRouteMode,
        primaryURL: String,
        lanURL: String,
        lanHostURL: String = "",
        tailscaleURL: String,
        tunnelURL: String,
        tailscaleHostname: String = "",
        token: String,
        tailscaleAuthKey: String? = nil
    ) throws {
        let normalizedLAN = lanURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedLANHost = lanHostURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTS = tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedTunnel = tunnelURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPrimary = primaryURL.trimmingCharacters(in: .whitespacesAndNewlines)

        for nonEmpty in [normalizedLAN, normalizedLANHost, normalizedTS, normalizedTunnel, normalizedPrimary] where !nonEmpty.isEmpty {
            guard let parsed = URLComponents(string: nonEmpty), allowed(parsed) else {
                throw ConnectionError.invalid
            }
        }

        let chosenPrimary: String? = switch mode {
        case .auto:
            [normalizedTunnel, normalizedTS, normalizedLAN, normalizedLANHost, normalizedPrimary].first { !$0.isEmpty }
        case .lan:
            [normalizedLANHost, normalizedLAN, normalizedPrimary, normalizedTS, normalizedTunnel].first { !$0.isEmpty }
        case .tailscale:
            [normalizedTS, normalizedPrimary, normalizedTunnel, normalizedLAN, normalizedLANHost].first { !$0.isEmpty }
        case .tunnel:
            [normalizedTunnel, normalizedPrimary, normalizedTS, normalizedLAN, normalizedLANHost].first { !$0.isEmpty }
        }

        guard let targetPrimary = chosenPrimary else {
            throw ConnectionError.invalid
        }

        try save(url: targetPrimary, token: token)
        SharedStorage.preferences.set(mode.rawValue, forKey: routeModeKey)
        SharedStorage.preferences.set(normalizedLAN, forKey: lanURLKey)
        SharedStorage.preferences.set(normalizedLANHost, forKey: lanHostURLKey)
        SharedStorage.preferences.set(normalizedTS, forKey: tailscaleURLKey)
        SharedStorage.preferences.set(tailscaleHostname.trimmingCharacters(in: .whitespacesAndNewlines), forKey: tailscaleHostKey)
        SharedStorage.preferences.set(normalizedTunnel, forKey: tunnelURLKey)
        try? SharedStorage.publishSettings()

        if let tailscaleAuthKey {
            let trimmedKey = tailscaleAuthKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedKey.isEmpty {
                clearTailscaleAuthKey()
            } else {
                try? saveTailscaleAuthKey(trimmedKey)
            }
        }
        Task { await ConnectionRouter.shared.refresh() }
    }

    @discardableResult
    static func importPairingText(_ raw: String) throws -> ConnectionPairingPayload {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let payload: ConnectionPairingPayload
        if trimmed.lowercased().hasPrefix("tokenboard://") {
            guard let components = URLComponents(string: trimmed),
                  components.host?.lowercased() == "pair" else {
                throw ConnectionError.invalid
            }
            var dict: [String: String] = [:]
            for item in components.queryItems ?? [] {
                if let val = item.value {
                    dict[item.name] = val
                }
            }
            payload = ConnectionPairingPayload(
                version: dict["v"].flatMap(Int.init),
                deviceName: dict["device"],
                mode: dict["mode"],
                lanUrl: dict["lan"],
                lanHostUrl: dict["lanHost"],
                tailscaleUrl: dict["tailscale"],
                tailscaleHostname: dict["tsHost"],
                tunnelUrl: dict["tunnel"],
                token: dict["token"]
            )
        } else {
            guard let data = trimmed.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode(ConnectionPairingPayload.self, from: data) else {
                throw ConnectionError.invalid
            }
            payload = decoded
        }

        let resolvedToken = payload.token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard resolvedToken.count >= 32 else { throw ConnectionError.invalid }
        let mode = payload.mode.flatMap(ConnectionRouteMode.init(rawValue:)) ?? .auto
        let lan = payload.lanUrl ?? ""
        let lanHost = payload.lanHostUrl ?? ""
        let ts = payload.tailscaleUrl ?? ""
        let tunnel = payload.tunnelUrl ?? ""
        let fallbackPrimary = [tunnel, ts, lan, lanHost].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""

        try saveRoutes(
            mode: mode,
            primaryURL: fallbackPrimary,
            lanURL: lan,
            lanHostURL: lanHost,
            tailscaleURL: ts,
            tunnelURL: tunnel,
            tailscaleHostname: payload.tailscaleHostname ?? "",
            token: resolvedToken
        )

        if let deviceName = payload.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceName.isEmpty {
            SharedStorage.preferences.set(deviceName, forKey: codeDeviceNameKey)
        }
        NotificationCenter.default.post(name: .tokenboardGatewayPairingCompleted, object: nil)
        return payload
    }

    static func tailscaleAuthKey() -> String {
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tailscaleService,
            kSecAttrAccount as String: tailscaleAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            return SharedStorage.preferences.string(forKey: "simulatorTailscaleAuthKey") ?? ""
        }
        #endif
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else { return "" }
        item.removeAll()
        return value
    }

    static func saveTailscaleAuthKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else {
            clearTailscaleAuthKey()
            return
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tailscaleService,
            kSecAttrAccount as String: tailscaleAccount,
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement {
            SharedStorage.preferences.set(value, forKey: "simulatorTailscaleAuthKey")
            return
        }
        #endif
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ConnectionError.keychain }
        } else if status != errSecSuccess {
            throw ConnectionError.keychain
        }
    }

    static func clearTailscaleAuthKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: tailscaleService,
            kSecAttrAccount as String: tailscaleAccount,
        ]
        SecItemDelete(query as CFDictionary)
        #if DEBUG && targetEnvironment(simulator)
        SharedStorage.preferences.removeObject(forKey: "simulatorTailscaleAuthKey")
        #endif
    }

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    private static var sharedQuery: [String: Any] {
        var item = query
        item[kSecAttrAccessGroup as String] = SharedStorage.sharedAccessGroup
        return item
    }

    private static func saveSharedToken(_ token: String) throws {
        let group = SharedStorage.sharedAccessGroup
        guard !group.isEmpty, !group.contains("$(") else { throw ConnectionError.keychain }
        let data = Data(token.utf8)
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        let status = SecItemUpdate(sharedQuery as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = sharedQuery; attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ConnectionError.keychain }
        } else if status != errSecSuccess { throw ConnectionError.keychain }
    }

    private static func saveToken(_ token: String, simulatorTest: Bool) throws {
        let data = Data(token.utf8)
        let attributes = [kSecValueData as String: data,
                          kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as [String: Any]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement && simulatorTest {
            UserDefaults.standard.set(token, forKey: "simulatorTestToken")
            tokenCacheLock.withLock { cachedTokenValue = token }
            return
        }
        #endif
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            let added = SecItemAdd(item as CFDictionary, nil)
            #if DEBUG
            if added != errSecSuccess { NSLog("TokenBoard Keychain add status: %d", added) }
            #endif
            guard added == errSecSuccess else { throw ConnectionError.keychain }
        } else if status != errSecSuccess {
            #if DEBUG
            NSLog("TokenBoard Keychain update status: %d", status)
            #endif
            throw ConnectionError.keychain
        }
        tokenCacheLock.withLock {
            cachedTokenValue = token
            hasSyncedSharedToken = false
        }
    }

    static func token() throws -> String {
        if let cached = tokenCacheLock.withLock({ cachedTokenValue }) {
            return cached
        }
        #if WIDGET_EXTENSION
        var shared = sharedQuery
        shared[kSecReturnData as String] = true
        shared[kSecMatchLimit as String] = kSecMatchLimitOne
        var sharedResult: CFTypeRef?
        if SecItemCopyMatching(shared as CFDictionary, &sharedResult) == errSecSuccess,
           let data = sharedResult as? Data, let value = String(data: data, encoding: .utf8) {
            tokenCacheLock.withLock { cachedTokenValue = value }
            return value
        }
        #endif
        var item = query
        item[kSecReturnData as String] = true
        item[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(item as CFDictionary, &result)
        #if DEBUG && targetEnvironment(simulator)
        if status == errSecMissingEntitlement,
           let parts = URLComponents(string: urlText),
           parts.scheme?.lowercased() == "http",
           isPrivateOrLocalHost(parts.host ?? ""),
           let value = SharedStorage.preferences.string(forKey: "simulatorTestToken") {
            tokenCacheLock.withLock { cachedTokenValue = value }
            return value
        }
        #endif
        guard status == errSecSuccess,
              let data = result as? Data, let value = String(data: data, encoding: .utf8) else { throw ConnectionError.keychain }
        #if !WIDGET_EXTENSION
        let shouldSync = tokenCacheLock.withLock {
            cachedTokenValue = value
            guard !hasSyncedSharedToken else { return false }
            hasSyncedSharedToken = true
            return true
        }
        if shouldSync {
            try? saveSharedToken(value)
        }
        #else
        tokenCacheLock.withLock { cachedTokenValue = value }
        #endif
        return value
    }

    // One-time provisioning is copied into this app's container by devicectl.
    static func importProvisionIfPresent() throws {
        #if DEBUG
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("tokenboard-provision.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        struct Provision: Decodable { let url: String; let token: String }
        let value = try JSONDecoder().decode(Provision.self, from: Data(contentsOf: url))
        try save(url: value.url, token: value.token)
        #endif
    }
}

actor ConnectionRouter {
    static let shared = ConnectionRouter()

    struct Selection: Equatable, Sendable {
        let urls: [String]
        let lanURLs: Set<String>
        let mode: ConnectionRouteMode
        let preferLAN: Bool
    }

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "tokenboard.connection-path")
    // 探测和实际快照共用无痕连接池，禁止重定向与 Cookie。
    nonisolated static let gatewaySession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()
    private var receivedInitialPath = false
    private var monitoring = false
    private var cellularOnly = false
    private var generation = 0
    private var cached: (Selection, Date, [String])?
    private var pending: (key: Selection, generation: Int, task: Task<[String], Never>)?

    func invalidate() {
        generation += 1
        cached = nil
        pending?.task.cancel()
        pending = nil
    }

    func refresh() async {
        invalidate()
        _ = await candidates()
    }

    private func updateNetwork(cellularOnly: Bool) async {
        let first = !receivedInitialPath
        receivedInitialPath = true
        if first && self.cellularOnly == cellularOnly { return }
        self.cellularOnly = cellularOnly
        await refresh()
    }

    func candidates() async -> [String] {
        if !monitoring {
            monitoring = true
            monitor.pathUpdateHandler = { [weak self] path in
                let cellular = path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
                Task { await self?.updateNetwork(cellularOnly: cellular) }
            }
            monitor.start(queue: queue)
        }
        let urls = ConnectionSettings.resolvedCandidateURLs()
        let lanURLs = Set(urls.filter { ConnectionSettings.routeLabel(for: $0) == "局域网" })
        let key = Self.selection(urls: urls, lanURLs: lanURLs, cellularOnly: cellularOnly,
                                 mode: ConnectionSettings.routeMode, preferLAN: ConnectionSettings.preferLANWhenAvailable)
        guard !key.urls.isEmpty else { return [] }
        if let cached, cached.0 == key, Date().timeIntervalSince(cached.1) < 180 { return cached.2 }
        if let pending, pending.key == key, pending.generation == generation {
            let result = await pending.task.value
            return pending.generation == generation ? result : await candidates()
        }
        if pending != nil { invalidate() }
        let current = generation
        let task = Task { await Self.probe(key) }
        pending = (key, current, task)
        let result = await task.value
        guard current == generation else { return await candidates() }
        cached = (key, Date(), result)
        pending = nil
        return result
    }

    nonisolated static func canRepeatRequest(_ method: String, after error: Error) -> Bool {
        let readOnly = method == "GET" || method == "HEAD"
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return true
        case .timedOut, .networkConnectionLost:
            return readOnly
        default:
            return false
        }
    }

    nonisolated static func selection(urls: [String], lanURLs: Set<String>, cellularOnly: Bool,
                                      mode: ConnectionRouteMode, preferLAN: Bool) -> Selection {
        let filtered = cellularOnly ? urls.filter { !lanURLs.contains($0) } : urls
        let activeLAN = cellularOnly ? Set<String>() : Set(filtered.filter { lanURLs.contains($0) })
        return Selection(urls: filtered, lanURLs: activeLAN, mode: mode, preferLAN: preferLAN)
    }

    nonisolated static func probe(_ selection: Selection, using check: @escaping @Sendable (String, TimeInterval) async -> Bool) async -> [String] {
        // 单线路探测无论成败都返回原地址，直接发业务请求可省去一次往返。
        guard selection.urls.count > 1 else { return selection.urls }
        return await withTaskGroup(of: (String, Bool).self) { group in
            for base in selection.urls {
                group.addTask { (base, await check(base, selection.lanURLs.contains(base) ? 0.75 : 2.5)) }
            }
            let preferLAN = selection.preferLAN || selection.mode == .lan
            let lanGroup = selection.urls.filter { selection.lanURLs.contains($0) }
            let remote = selection.urls.filter { !selection.lanURLs.contains($0) }
            let lanBucket = lanGroup.isEmpty ? [] : [lanGroup]
            let remoteBuckets = selection.mode == .auto ? (remote.isEmpty ? [] : [remote]) : remote.map { [$0] }
            let groups = (preferLAN ? lanBucket : []) + remoteBuckets + (preferLAN ? [] : lanBucket)
            var completed: Set<String> = []
            var healthy: [String] = []
            for await (base, reachable) in group {
                completed.insert(base)
                if reachable { healthy.append(base) }
                for routes in groups {
                    if let winner = healthy.first(where: { routes.contains($0) }) {
                        group.cancelAll()
                        let ranked = groups.flatMap { routes in healthy.filter { routes.contains($0) && $0 != winner } }
                        let known = [winner] + ranked
                        return known + selection.urls.filter { !known.contains($0) }
                    }
                    if !routes.allSatisfy({ completed.contains($0) }) { break }
                }
            }
            return selection.urls
        }
    }

    private nonisolated static func probe(_ selection: Selection) async -> [String] {
        await probe(selection) { base, timeout in
            guard let url = URL(string: base)?.appending(path: "healthz") else { return false }
            let session = gatewaySession
            do {
                var request = URLRequest(
                    url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout
                )
                request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
                let (_, response) = try await session.data(for: request)
                return (response as? HTTPURLResponse)?.statusCode == 200
            } catch { return false }
        }
    }

}

final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

actor RemoteSnapshotRepository: SnapshotRepository {
    static let shared = RemoteSnapshotRepository()
    private let session = ConnectionRouter.gatewaySession
    private var lastCacheWarning: String?
    private var cacheURL: URL {
        let host = ConnectionSettings.resolvedCandidateURLs().sorted().joined(separator: "\n")
        let scope = SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("last-snapshot-\(scope).json")
    }

    func fetchSnapshot() async throws -> DashboardSnapshot {
        try await fetchSnapshot(force: false)
    }

    func fetchSnapshot(force: Bool) async throws -> DashboardSnapshot {
        try await fetchSnapshot(force: force, partial: true)
    }

    func fetchSettledSnapshot() async throws -> DashboardSnapshot {
        try await fetchSnapshot(force: false, partial: false)
    }

    private func fetchSnapshot(force: Bool, partial: Bool) async throws -> DashboardSnapshot {
        try ConnectionSettings.importProvisionIfPresent()
        let destination = cacheURL
        let candidates = await ConnectionRouter.shared.candidates()
        guard destination == cacheURL else { throw CancellationError() }
        let token = try ConnectionSettings.token()
        var lastError: Error = ConnectionError.invalid
        var loaded: Data?
        for (index, candidate) in candidates.enumerated() {
            try Task.checkCancellation()
            guard let base = URL(string: candidate) else { continue }
            var endpoint = base.appending(path: "api/v1/snapshot")
            var queryItems: [URLQueryItem] = []
            #if WIDGET_EXTENSION
            queryItems.append(URLQueryItem(name: "widget", value: "1"))
            #else
            if T3Settings.isConfigured {
                queryItems.append(URLQueryItem(name: "balances_only", value: "1"))
            }
            #endif
            if force {
                queryItems.append(URLQueryItem(name: "force", value: "1"))
            }
            if !queryItems.isEmpty, var comps = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) {
                comps.queryItems = queryItems
                if let updatedURL = comps.url { endpoint = updatedURL }
            }
            // 普通读请求有备用线路时快速切换。强刷和等待采集结束的请求保留完整预算。
            let fastFallback = partial && !force && index + 1 < candidates.count
            var request = URLRequest(url: endpoint,
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: fastFallback ? 5 : 25)
            request.setValue(partial ? "1" : "0", forHTTPHeaderField: "X-TokenBoard-Partial")
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("TokenBoard/1.0", forHTTPHeaderField: "User-Agent")
            request.setValue("1", forHTTPHeaderField: "X-TokenBoard-Stale-OK")
            let session = self.session
            do {
                loaded = try await SnapshotRequest.load(
                    perform: { try await session.data(for: request) },
                    allowsRetry: !(fastFallback || force),
                    waitBeforeRetry: { try await Task.sleep(for: .milliseconds(800)) }
                )
                break
            } catch {
                if Task.isCancelled { throw error }
                if case ConnectionError.unauthorized = error { throw error }
                if case ConnectionError.forbidden = error { throw error }
                if case ConnectionError.server(let status) = error, status < 500 { throw error }
                lastError = error
                await ConnectionRouter.shared.invalidate()
                if force, !ConnectionRouter.canRepeatRequest("POST", after: error) { throw error }
            }
        }
        try Task.checkCancellation()
        guard destination == cacheURL else { throw CancellationError() }
        guard let data = loaded else { throw lastError }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var snapshot = try decoder.decode(DashboardSnapshot.self, from: data)
        guard !snapshot.isDemo else { throw ConnectionError.badResponse }
        // 小组件只消费网关数据，完整共享快照只能由 App 合并所有来源后发布。
        #if !WIDGET_EXTENSION
        let previous = readCachedSnapshot()
        let history = previous?.monthlyActivity ?? previous?.dailyActivity
        snapshot.monthlyActivity = snapshot.dailyActivity?.retainingHistory(from: history) ?? history
        lastCacheWarning = SnapshotCache.persist(file: {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(snapshot).write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            var storedURL = destination
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? storedURL.setResourceValues(values)
        }, shared: {})
        #endif
        return snapshot
    }

    func cacheWarning() async -> String? { lastCacheWarning }

    func cachedSnapshot() async -> DashboardSnapshot? {
        readCachedSnapshot()
    }

    private func readCachedSnapshot() -> DashboardSnapshot? {
        guard let data = try? Data(contentsOf: cacheURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(DashboardSnapshot.self, from: data)
    }
}

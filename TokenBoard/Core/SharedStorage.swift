import Foundation
import Security

struct SharedWidgetSettings: Codable {
    var appearance: String = "跟随系统"
    var hideAmounts: Bool = false
    var showUsedQuota: Bool = false
    var snapshotURL: String = ""
    var lanURL: String = ""
    var tailscaleURL: String = ""
    var tunnelURL: String = ""
    var routeMode: String = "auto"
    var preferLANWhenAvailable: Bool = true

    init(
        appearance: String = "跟随系统",
        hideAmounts: Bool = false,
        showUsedQuota: Bool = false,
        snapshotURL: String = "",
        lanURL: String = "",
        tailscaleURL: String = "",
        tunnelURL: String = "",
        routeMode: String = "auto",
        preferLANWhenAvailable: Bool = true
    ) {
        self.appearance = appearance
        self.hideAmounts = hideAmounts
        self.showUsedQuota = showUsedQuota
        self.snapshotURL = snapshotURL
        self.lanURL = lanURL
        self.tailscaleURL = tailscaleURL
        self.tunnelURL = tunnelURL
        self.routeMode = routeMode
        self.preferLANWhenAvailable = preferLANWhenAvailable
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appearance = try c.decodeIfPresent(String.self, forKey: .appearance) ?? "跟随系统"
        hideAmounts = try c.decodeIfPresent(Bool.self, forKey: .hideAmounts) ?? false
        showUsedQuota = try c.decodeIfPresent(Bool.self, forKey: .showUsedQuota) ?? false
        snapshotURL = try c.decodeIfPresent(String.self, forKey: .snapshotURL) ?? ""
        lanURL = try c.decodeIfPresent(String.self, forKey: .lanURL) ?? ""
        tailscaleURL = try c.decodeIfPresent(String.self, forKey: .tailscaleURL) ?? ""
        tunnelURL = try c.decodeIfPresent(String.self, forKey: .tunnelURL) ?? ""
        routeMode = try c.decodeIfPresent(String.self, forKey: .routeMode) ?? "auto"
        preferLANWhenAvailable = try c.decodeIfPresent(Bool.self, forKey: .preferLANWhenAvailable) ?? true
    }
}

// The host and widget share only the protected keychain group. The host retains
// its existing standard defaults and private keychain entries for upgrades.
enum SharedStorage {
    static let preferences = UserDefaults.standard
    private static let rawAccessGroup =
        (Bundle.main.object(forInfoDictionaryKey: "TokenBoardSharedKeychainGroup") as? String) ?? ""
    private static let probeGroup: String? = {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
        return detectedProbeGroup(forBundleID: bundleID)
    }()
    private static let detectedPrefix: String? =
        accessGroupPrefix(probeGroup: probeGroup, bundleID: Bundle.main.bundleIdentifier)
    static let sharedAccessGroup: String = {
        let raw = rawAccessGroup
        guard !raw.isEmpty, !raw.contains("$(") else { return raw }
        if let prefix = detectedPrefix, !raw.hasPrefix(prefix) {
            return prefix + raw
        }
        return raw
    }()
    // Signers differ in entitlements order/default group, so the probe may land
    // outside the bundle-ID group; try every plausible shared group in order.
    private static let candidateAccessGroups: [String] = {
        var list = [sharedAccessGroup, rawAccessGroup]
        if let probeGroup, probeGroup.hasSuffix(".shared") { list.append(probeGroup) }
        if let prefix = detectedPrefix, !rawAccessGroup.hasPrefix(prefix) {
            list.append(prefix + rawAccessGroup)
        }
        var seen = Set<String>()
        return list.filter { !$0.isEmpty && !$0.contains("$(") && seen.insert($0).inserted }
    }()
    private static let service = "local.tokenboard.widget.shared"

    private static func accessGroupPrefix(probeGroup: String?, bundleID: String?) -> String? {
        guard let group = probeGroup else { return nil }
        if let bundleID, group.hasSuffix("." + bundleID) {
            let prefix = String(group.dropLast(bundleID.count))
            return prefix.isEmpty ? nil : prefix
        }
        guard let first = group.split(separator: ".").first, first.count == 10,
              first.allSatisfy({ $0.isNumber || ($0.isLetter && $0.isUppercase) }) else {
            return nil
        }
        return String(first) + "."
    }

    private static func detectedProbeGroup(forBundleID bundleID: String) -> String? {
        let probeQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.tokenboard.group-probe",
            kSecAttrAccount as String: bundleID,
        ]
        var readQuery = probeQuery
        readQuery[kSecReturnAttributes as String] = true
        readQuery[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        var status = SecItemCopyMatching(readQuery as CFDictionary, &result)
        var hasProbe = (status == errSecSuccess)
        if status == errSecItemNotFound {
            var addQuery = probeQuery
            addQuery[kSecValueData as String] = Data([0])
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecReturnAttributes as String] = true
            status = SecItemAdd(addQuery as CFDictionary, &result)
            hasProbe = (status == errSecSuccess)
        }
        defer {
            if hasProbe {
                SecItemDelete(probeQuery as CFDictionary)
            }
        }
        guard status == errSecSuccess,
              let attrs = result as? [String: Any],
              let group = attrs[kSecAttrAccessGroup as String] as? String else {
            return nil
        }
        return group
    }

    private static func query(_ account: String, group: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account, kSecAttrAccessGroup as String: group]
    }
    private static func read(_ account: String) -> Data? {
        for group in candidateAccessGroups {
            var item = query(account, group: group)
            item[kSecReturnData as String] = true
            item[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            if SecItemCopyMatching(item as CFDictionary, &result) == errSecSuccess,
               let data = result as? Data {
                return data
            }
        }
        return nil
    }
    private static func write(_ data: Data, account: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        for group in candidateAccessGroups {
            let q = query(account, group: group)
            let status = SecItemUpdate(q as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess { return }
            if status == errSecItemNotFound {
                var item = q; attributes.forEach { item[$0.key] = $0.value }
                if SecItemAdd(item as CFDictionary, nil) == errSecSuccess { return }
            }
        }
        throw ConnectionError.keychain
    }
    static func migratePreferences() { try? publishSettings() }
    static func publishSettings() throws {
        let preferLAN = preferences.object(forKey: "connection.preferLAN") as? Bool ?? true
        let settings = SharedWidgetSettings(
            appearance: preferences.string(forKey: "appearance") ?? "跟随系统",
            hideAmounts: preferences.bool(forKey: "hideAmounts"),
            showUsedQuota: preferences.bool(forKey: "showUsedQuota"),
            snapshotURL: preferences.string(forKey: "snapshotURL") ?? "",
            lanURL: preferences.string(forKey: "connection.lanURL") ?? "",
            tailscaleURL: preferences.string(forKey: "connection.tailscaleURL") ?? "",
            tunnelURL: preferences.string(forKey: "connection.tunnelURL") ?? "",
            routeMode: preferences.string(forKey: "connection.routeMode") ?? "auto",
            preferLANWhenAvailable: preferLAN
        )
        try write(JSONEncoder().encode(settings), account: "settings-v2")
    }
    static func readSettings() -> SharedWidgetSettings {
        guard let data = read("settings-v2"), let settings = try? JSONDecoder().decode(SharedWidgetSettings.self, from: data) else {
            return SharedWidgetSettings()
        }
        return settings
    }
    static func save(_ snapshot: DashboardSnapshot) throws {
        guard !snapshot.isDemo else { return }
        let compact = DashboardSnapshot(generatedAt: snapshot.generatedAt, isDemo: false,
                                       accounts: snapshot.accounts, balances: snapshot.balances, usage: [],
                                       isStale: snapshot.isStale, refreshingSources: snapshot.refreshingSources,
                                       staleSources: snapshot.staleSources)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try write(encoder.encode(compact), account: "snapshot-v2")
    }
    static func clearSnapshot() {
        for group in candidateAccessGroups {
            SecItemDelete(query("snapshot-v2", group: group) as CFDictionary)
        }
    }
    static func load() -> DashboardSnapshot? {
        guard let data = read("snapshot-v2") else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(DashboardSnapshot.self, from: data), !snapshot.isDemo else { return nil }
        return snapshot
    }
    #if DEBUG
    static func verifyKeychainAccess() throws {
        let name = "test-" + UUID().uuidString
        let value = Data("widget-sharing-check".utf8)
        try write(value, account: name)
        defer { candidateAccessGroups.forEach { SecItemDelete(query(name, group: $0) as CFDictionary) } }
        guard read(name) == value else { throw ConnectionError.keychain }
    }
    #endif
}

import Foundation
import Security

/// 手机本地保存的机场订阅：链接只落在本机钥匙串，不再依赖 Mac 转发。
struct VpnSubscriptionSource: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var url: String
    var enabled: Bool = true

    var hostDescription: String {
        URLComponents(string: url)?.host ?? url
    }
}

/// 一次读取结果，含失败原因；失败时不保留旧数值，避免界面继续显示假数据。
struct VpnTrafficRecord: Codable, Equatable, Sendable {
    var id: String
    var info: VpnTrafficInfo?
    var errorMessage: String?
    var observedAt: Date?
}

/// 只放行同域重定向：订阅链接常 302 到同一台机器的 CDN，跨域跳转一律拒绝，避免把令牌带给第三方。
final class SameHostRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let origin = response.url?.host?.lowercased(),
              let target = request.url?.host?.lowercased(),
              origin == target else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

enum VpnSourceStoreError: LocalizedError, Sendable {
    case keychain

    var errorDescription: String? { "无法读写本机钥匙串，请确认设备已解锁后重试。" }
}

actor VpnTrafficStore {
    static let shared = VpnTrafficStore()

    private static let keychainService = "local.tokenboard.vpn.sources"
    private static let keychainAccount = "sources"

    private var cachedSources: [VpnSubscriptionSource]?
    private var cachedRecords: [String: VpnTrafficRecord]?
    private var lastRefresh: Date?

    private var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("vpn-traffic-cache.json")
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    // MARK: - 订阅来源（钥匙串）

    func sources() -> [VpnSubscriptionSource] {
        if let cachedSources { return cachedSources }
        let loaded = (try? readKeychainSources()) ?? []
        cachedSources = loaded
        return loaded
    }

    @discardableResult
    func save(_ source: VpnSubscriptionSource) throws -> [VpnSubscriptionSource] {
        var list = sources()
        let cleaned = VpnSubscriptionSource(
            id: source.id,
            name: source.name.trimmingCharacters(in: .whitespacesAndNewlines),
            url: source.url.trimmingCharacters(in: .whitespacesAndNewlines),
            enabled: source.enabled
        )
        if let index = list.firstIndex(where: { $0.id == cleaned.id }) {
            list[index] = cleaned
        } else {
            list.append(cleaned)
        }
        try persist(list)
        return list
    }

    @discardableResult
    func delete(id: String) throws -> [VpnSubscriptionSource] {
        var list = sources()
        list.removeAll { $0.id == id }
        try persist(list)
        var records = records()
        if records.removeValue(forKey: id) != nil { persistRecords(records) }
        return list
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, id: String) throws -> [VpnSubscriptionSource] {
        var list = sources()
        guard let index = list.firstIndex(where: { $0.id == id }) else { return list }
        list[index].enabled = enabled
        try persist(list)
        return list
    }

    private func persist(_ list: [VpnSubscriptionSource]) throws {
        try writeKeychainSources(list)
        cachedSources = list
        if list.isEmpty {
            cachedRecords = [:]
            persistRecords([:])
        }
    }

    private func readKeychainSources() throws -> [VpnSubscriptionSource] {
        var query = Self.keychainQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = result as? Data else { throw VpnSourceStoreError.keychain }
        return (try? Self.decoder.decode([VpnSubscriptionSource].self, from: data)) ?? []
    }

    private func writeKeychainSources(_ list: [VpnSubscriptionSource]) throws {
        let data = try Self.encoder.encode(list)
        let query = Self.keychainQuery()
        if list.isEmpty {
            SecItemDelete(query as CFDictionary)
            return
        }
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            attributes.forEach { item[$0.key] = $0.value }
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw VpnSourceStoreError.keychain }
        } else if status != errSecSuccess {
            throw VpnSourceStoreError.keychain
        }
    }

    private static func keychainQuery() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: keychainService,
         kSecAttrAccount as String: keychainAccount]
    }

    // MARK: - 缓存

    func records() -> [String: VpnTrafficRecord] {
        if let cachedRecords { return cachedRecords }
        let loaded = (try? Data(contentsOf: cacheURL))
            .flatMap { try? Self.decoder.decode([String: VpnTrafficRecord].self, from: $0) } ?? [:]
        cachedRecords = loaded
        return loaded
    }

    private func persistRecords(_ records: [String: VpnTrafficRecord]) {
        cachedRecords = records
        do {
            try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Self.encoder.encode(records).write(to: cacheURL, options: .atomic)
        } catch {
            // 缓存失败不影响读数，下一次刷新会重写。
        }
    }

    // MARK: - 读取

    /// 读取单条订阅链接的真实流量信息（不持久化，供「测试读取」使用）。
    static func fetchTraffic(urlString: String, timeout: TimeInterval = 20) async throws -> VpnTrafficInfo {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil else {
            throw VpnTrafficError.invalidURL
        }
        if scheme == "http" { throw VpnTrafficError.httpsRequired }
        guard scheme == "https", let url = components.url else { throw VpnTrafficError.invalidURL }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        // 机场面板只对 Clash 的 UA 返回 subscription-userinfo，浏览器 UA 拿不到流量头。
        request.setValue("Clash", forHTTPHeaderField: "User-Agent")
        request.setValue("TokenBoard/1.0", forHTTPHeaderField: "X-TokenBoard-Client")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: SameHostRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw VpnTrafficError.network(VpnTrafficError.localizedDetail(for: error))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw VpnTrafficError.network(error.localizedDescription)
        }
        _ = data
        guard let http = response as? HTTPURLResponse else { throw VpnTrafficError.invalidURL }
        guard (200..<300).contains(http.statusCode) else { throw VpnTrafficError.httpStatus(http.statusCode) }
        let header = http.value(forHTTPHeaderField: "subscription-userinfo") ?? ""
        return try VpnTrafficInfo.parse(userInfo: header)
    }

    /// 拉取全部启用的订阅，返回可直接展示的余额卡片。
    @discardableResult
    func refreshAll(minInterval: TimeInterval = 45, force: Bool = false) async -> [BalanceAccount] {
        let list = sources().filter(\.enabled)
        guard !list.isEmpty else {
            return balanceAccounts()
        }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < minInterval {
            return balanceAccounts()
        }

        let results = await withTaskGroup(of: (String, Result<VpnTrafficInfo, Error>).self) { group in
            for source in list {
                group.addTask {
                    do {
                        return (source.id, .success(try await Self.fetchTraffic(urlString: source.url)))
                    } catch {
                        return (source.id, .failure(error))
                    }
                }
            }
            var collected: [(String, Result<VpnTrafficInfo, Error>)] = []
            for await item in group { collected.append(item) }
            return collected
        }

        var records = records()
        let now = Date()
        for (id, result) in results {
            switch result {
            case .success(let info):
                records[id] = VpnTrafficRecord(id: id, info: info, errorMessage: nil, observedAt: now)
            case .failure(let error):
                if error is CancellationError { continue }
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                records[id] = VpnTrafficRecord(id: id, info: nil, errorMessage: message, observedAt: now)
            }
        }
        // 清掉已删除来源的残留记录。
        let liveIDs = Set(sources().map(\.id))
        records = records.filter { liveIDs.contains($0.key) }
        persistRecords(records)
        lastRefresh = now
        return balanceAccounts()
    }

    /// 不触发网络，只用缓存拼出当前可展示的余额卡片（首屏 / 小组件共用）。
    func balanceAccounts() -> [BalanceAccount] {
        let records = records()
        return sources()
            .filter(\.enabled)
            .map { balanceAccount(for: $0, record: records[$0.id]) }
    }

    private func balanceAccount(for source: VpnSubscriptionSource, record: VpnTrafficRecord?) -> BalanceAccount {
        if let info = record?.info {
            if let remaining = info.remainingGB, let total = info.totalGB, total > 0 {
                return BalanceAccount(
                    id: source.id,
                    name: source.name,
                    symbol: "cloud",
                    value: VpnTrafficInfo.format(gb: remaining),
                    unit: "GB",
                    caption: info.isExpired ? "已过期 · 剩余流量" : "剩余流量",
                    remainingAmount: remaining,
                    totalAmount: total,
                    usedCaption: "已用流量",
                    observedAt: record?.observedAt,
                    expiresAt: info.expiresAt
                )
            }
            return BalanceAccount(
                id: source.id,
                name: source.name,
                symbol: "cloud",
                value: VpnTrafficInfo.format(gb: info.usedGB),
                unit: "GB",
                caption: "已用流量 · 不限量",
                remainingAmount: nil,
                totalAmount: nil,
                usedCaption: "已用流量",
                observedAt: record?.observedAt,
                expiresAt: info.expiresAt
            )
        }
        return BalanceAccount(
            id: source.id,
            name: source.name,
            symbol: "cloud",
            value: "—",
            unit: "GB",
            caption: record?.errorMessage ?? "尚未读取",
            remainingAmount: nil,
            totalAmount: nil,
            usedCaption: "已用流量",
            observedAt: record?.observedAt,
            expiresAt: nil
        )
    }
}

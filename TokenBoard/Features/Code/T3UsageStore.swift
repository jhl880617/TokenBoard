import CryptoKit
import Foundation
import Observation

private func usageDigest(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
}

/// 手机的自然日与 T3 的滚动 24 小时有不同的起点。两者都用左闭右开的绝对时间区间。
struct T3UsagePlan: Sendable {
    let now: Date
    let calendar: Calendar
    let filter: CodeJSONValue?
    let force: Bool

    init(now: Date, zone: TimeZone, config: CodeJSONValue, force: Bool) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.firstWeekday = 2
        self.calendar = calendar
        self.now = now
        self.force = force
        let settings = config.field("settings") ?? config.field("sparseSettings")
        // Nightly 在合并模型别名之前应用 include/exclude，不能在手机对返回的别名再筛一次。
        filter = settings?.field("usageModelFilter")
    }

    func day(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year!, parts.month!, parts.day!)
    }

    var midnight: Date { calendar.startOfDay(for: now) }
    var firstDay: Date { calendar.date(byAdding: .day, value: -181, to: midnight)! }
    var rollingEnd: Date { Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60) }
    var rollingStart: Date { rollingEnd.addingTimeInterval(-86_400) }

    var daily: CodeJSONValue { payload(from: firstDay, to: now, hourly: false) }
    var rolling: CodeJSONValue { payload(from: rollingStart, to: rollingEnd, hourly: true) }
    var today: [CodeJSONValue] {
        // 夏令时回拨日可能超过 24 小时，Nightly 单次只接受至多 24 小时。
        var start = midnight
        var requests: [CodeJSONValue] = []
        while start < now {
            let end = min(now, start.addingTimeInterval(86_400))
            requests.append(payload(from: start, to: end, hourly: true))
            start = end
        }
        return requests
    }

    private func payload(from start: Date, to end: Date, hourly: Bool) -> CodeJSONValue {
        var fields: [String: CodeJSONValue] = [
            "sinceDay": .string(day(start)), "untilDay": .string(day(end)),
            "timeZone": .string(calendar.timeZone.identifier), "resolution": .string(hourly ? "hour" : "day")
        ]
        if hourly {
            let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            fields["sinceTime"] = .string(start.formatted(format))
            fields["untilTime"] = .string(end.formatted(format))
        }
        if force { fields["awaitRefresh"] = .bool(true) }
        if let filter { fields["modelFilter"] = filter }
        return .object(fields)
    }
}

private struct UsageIdentity: Sendable {
    let id: String
    let name: String

    static func driver(_ raw: String) -> String {
        switch raw.lowercased() {
        case "openai-codex": "codex"
        case "claude-code", "claude_code", "claudeagent": "claude"
        case "agy": "antigravity"
        case "grokbuild": "grok-build"
        case "kiro-cli": "kiro"
        case "opencode-v2": "opencode"
        case "muse": "museai"
        default: raw.lowercased()
        }
    }

    static func resolve(driver: String, instance: String?, label: String? = nil) -> Self {
        let name = switch driver {
        case "cursor": "Cursor"
        case "claude": "Claude Code"
        case "museai": "Muse"
        default: CodeHarnessIconAsset.displayName(engine: driver)
        }
        guard let instance, !instance.isEmpty, self.driver(instance) != driver else {
            return Self(id: driver, name: name)
        }
        let escaped = instance.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "#", with: "%23")
        return Self(id: driver + "@" + escaped, name: name + " · " + (label == name ? instance : label ?? instance))
    }
}

/// 一个实例可能报告多个目录，多个实例也可能共用一个目录。只为能确认的映射使用账号名称。
private struct UsageSources {
    struct Source {
        let driver: String
        let path: String
        let instance: String?
        let rank: Int
    }

    private var owners: [String: Source] = [:]
    private let providers: [CodeJSONValue]
    private let instances: [String: CodeJSONValue]
    private let hasSources: Bool
    private(set) var drivers = Set<String>()
    private(set) var origins = Set<String>()

    init(summary: CodeJSONValue, config: CodeJSONValue) {
        providers = config.t3Array("providers")
        instances = (config.field("settings") ?? config.field("sparseSettings"))?.t3Object("providerInstances") ?? [:]
        let sources = summary.t3Array("sources")
        hasSources = !sources.isEmpty
        for source in sources {
            guard let fp = source.field("fingerprint"), let raw = fp.t3String("provider"),
                  let rank = ["ok", "partial", "failed"].firstIndex(of: source.t3String("status") ?? "ok") else { continue }
            let driver = UsageIdentity.driver(raw)
            let path = fp.t3String("resolvedHomePath") ?? ""
            let identity = fp.t3String("physicalSourceId") ?? [fp.t3String("hostId") ?? "", path, fp.t3String("volumeId") ?? ""].joined(separator: "\0")
            let key = driver + "\0" + identity
            if let existing = owners[key], existing.rank <= rank { continue }
            owners[key] = Source(driver: driver, path: path,
                                 instance: source.t3String("instanceId") ?? fp.t3String("instanceId"), rank: rank)
        }
        for source in owners.values where source.rank == 0 {
            drivers.insert(source.driver)
            if !source.path.isEmpty { origins.insert(source.driver + ":" + usageDigest(source.path)) }
        }
    }

    mutating func identity(for bucket: CodeJSONValue) -> UsageIdentity? {
        guard let raw = bucket.t3String("provider") else { return nil }
        let driver = UsageIdentity.driver(raw)
        let path = bucket.t3String("sourcePath")
        let matches = owners.values.filter { $0.driver == driver && (path == nil || $0.path == path) }
        guard !hasSources || !matches.isEmpty else { return nil }
        // 即使扫描不完整，已返回的桶仍是 T3 的统计结果。
        drivers.insert(driver)
        if let path { origins.insert(driver + ":" + usageDigest(path)) }
        let providerRows = providers.filter {
            UsageIdentity.driver($0.t3String("driver") ?? $0.t3String("instanceId") ?? "") == driver
        }
        let explicit = bucket.t3String("instanceId") ?? bucket.t3String("providerInstanceId")
            ?? (matches.count == 1 ? matches.first?.instance : nil)
        let matching = providerRows.filter { provider in
            guard let id = provider.t3String("instanceId") else { return false }
            if let explicit { return id == explicit }
            guard let path else { return providerRows.count == 1 }
            let cfg = instances[id]?.field("config") ?? provider.field("config")
            guard let home = cfg?.t3String("homePath")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !home.isEmpty else { return false }
            let suffix = home.hasPrefix("~/") ? String(home.dropFirst()) : home
            let parent = (path as NSString).deletingLastPathComponent
            return [path, parent].contains { home.hasPrefix("~/") ? $0.hasSuffix(suffix) : $0 == suffix }
        }
        let paths = Set(owners.values.filter { $0.driver == driver }.map(\.path)).sorted()
        let provider = matching.count == 1 ? matching.first : (providerRows.count == 1 && paths.count <= 1 && explicit == nil ? providerRows.first : nil)
        if let instance = explicit ?? provider?.t3String("instanceId") {
            return UsageIdentity.resolve(driver: driver, instance: instance, label: provider?.t3String("displayName"))
        }
        if let path, paths.count > 1, let index = paths.firstIndex(of: path) {
            let label: String
            if path.contains("/.t3/"), paths.filter({ $0.contains("/.t3/") }).count == 1 {
                label = "T3 托管"
            } else if (path as NSString).lastPathComponent.lowercased().hasSuffix("-cli"),
                      paths.filter({ ($0 as NSString).lastPathComponent.lowercased().hasSuffix("-cli") }).count == 1 {
                label = "CLI"
            } else {
                label = "来源 \(index + 1)"
            }
            return UsageIdentity.resolve(driver: driver, instance: "source-" + usageDigest(path), label: label)
        }
        return UsageIdentity.resolve(driver: driver, instance: nil)
    }
}

private struct UsageRow: Sendable {
    let day: String
    let hourStart: Date?
    let provider: UsageIdentity
    let model: String
    let input: Int
    let output: Int
    let read: Int
    let write: Int
    let reasoning: Int
    let records: Int
    let unpriced: Int
    let unpricedTokens: Int
    let cost: Double?
    var key: String { "t3:" + provider.id + ":" + model }
    var tokens: Int { input + output }

    init?(_ bucket: CodeJSONValue, sources: inout UsageSources) {
        guard let day = bucket.t3String("day"), let model = bucket.t3String("model"),
              let totals = bucket.field("totals"), let provider = sources.identity(for: bucket) else { return nil }
        self.provider = provider
        self.day = day
        self.model = model
        if let instant = bucket.t3String("hourStart") {
            guard let parsed = (try? Date(instant, strategy: .iso8601))
                ?? (try? Date(instant, strategy: .iso8601.time(includingFractionalSeconds: true))) else { return nil }
            hourStart = parsed
        } else {
            hourStart = nil
        }
        func count(_ field: String) -> Int { max(0, totals.t3Int(field) ?? 0) }
        read = count("cachedInputTokens")
        write = count("cacheCreationTokens")
        input = count("uncachedInputTokens") + read + write
        output = count("outputTokens")
        reasoning = min(output, count("reasoningTokens"))
        records = max(0, bucket.t3Int("records") ?? 0)
        let missing = bucket.t3String("costSource") == "unpriced"
        unpriced = missing ? max(1, records) : max(0, bucket.t3Int("unpricedRecords") ?? 0)
        if let tokens = bucket.t3Int("unpricedTokens") {
            unpricedTokens = max(0, tokens)
        } else {
            unpricedTokens = missing ? input + output : 0
        }
        let usd = bucket.field("costUsd")?.numberValue
        cost = !missing && (records == 0 || unpriced < records) && usd?.isFinite == true ? usd : nil
    }
}

/// 缓存只含归并后的数值与不可逆的来源标识，不保存配置、会话内容或 Mac 目录。
struct T3UsageLedger: Codable, Sendable {
    let asOf: Date
    let zone: String
    let daily: DailyActivity
    let periods: [UsageSummary]
    let windows: [UsageSummary]
    let drivers: Set<String>
    let origins: Set<String>
    let incomplete: Bool
    let pricing: T3UsagePricingInfo?
    let unpricedModels: [T3UnpricedModel]?

    init(plan: T3UsagePlan, config: CodeJSONValue, day: CodeJSONValue,
         today: [CodeJSONValue]?, rolling: CodeJSONValue? = nil) {
        asOf = plan.now
        zone = plan.calendar.timeZone.identifier
        var sources = UsageSources(summary: day, config: config)
        let firstDay = plan.day(plan.firstDay), lastDay = plan.day(plan.now)
        let days = day.t3Array("buckets").compactMap { UsageRow($0, sources: &sources) }
            .filter { $0.day >= firstDay && $0.day <= lastDay }
        if let raw = day.field("pricing") {
            pricing = T3UsagePricingInfo(status: raw.t3String("status"), source: raw.t3String("source"),
                                         fetchedAt: raw.t3String("fetchedAt"), knownModels: raw.t3Int("knownModels"))
        } else {
            pricing = nil
        }
        let unpricedGroups = Dictionary(grouping: days.filter { $0.unpriced > 0 || $0.unpricedTokens > 0 }, by: \.model)
        unpricedModels = unpricedGroups.map { model, items in
            let providers = Array(Set(items.map(\.provider.name))).sorted()
            return T3UnpricedModel(model: model, provider: providers.isEmpty ? nil : providers.joined(separator: " / "),
                                   tokenCount: items.reduce(0) { $0 + $1.unpricedTokens },
                                   requestCount: items.reduce(0) { $0 + $1.unpriced })
        }.sorted { $0.tokenCount == $1.tokenCount ? $0.model < $1.model : $0.tokenCount > $1.tokenCount }
        drivers = sources.drivers
        origins = sources.origins
        let responses = [day] + (today ?? []) + [rolling].compactMap { $0 }
        incomplete = today == nil || responses.contains { response in
            response.t3Array("sources").contains { $0.t3Bool("refreshing") == true || ["partial", "failed"].contains($0.t3String("status")) }
        }
        let calendar = plan.calendar
        func rows(_ summaries: [CodeJSONValue]) -> [UsageRow] {
            summaries.flatMap { summary in
                var sources = UsageSources(summary: summary, config: config)
                return summary.t3Array("buckets").compactMap { UsageRow($0, sources: &sources) }
            }
        }
        let todayHours = rows(today ?? []).filter {
            guard let hour = $0.hourStart else { return false }
            return hour >= plan.midnight && hour < plan.now
        }
        let rollingHours = rows([rolling].compactMap { $0 }).filter {
            guard let hour = $0.hourStart else { return false }
            return hour >= plan.rollingStart && hour < plan.rollingEnd
        }
        let byDate = Dictionary(grouping: days, by: \.day)
        daily = DailyActivity(startDate: firstDay, endDate: lastDay, days: byDate.keys.sorted().map { date in
            let models = Dictionary(grouping: byDate[date] ?? [], by: \.key).map { key, items -> DailyModel in
                let costs = items.compactMap(\.cost)
                return DailyModel(id: key, name: items[0].model, providerID: items[0].provider.id,
                                  source: items[0].provider.name, tokenCount: items.reduce(0) { $0 + $1.tokens },
                                  requestCount: items.reduce(0) { $0 + $1.records },
                                  estimatedCostUSD: costs.isEmpty ? nil : costs.reduce(0, +),
                                  unpricedRecords: items.reduce(0) { $0 + $1.unpriced })
            }.sorted { $0.id < $1.id }
            return ActivityDay(date: date, models: models)
        })

        func summary(period: UsagePeriod, start: Date, count: Int, window: T3UsageWindow? = nil,
                     previousStart: Date? = nil) -> UsageSummary {
            let hourly = period == .today
            let startDay = plan.day(start)
            let current = window == .hours ? rollingHours : days.filter { $0.day >= startDay }
            var priorModels: [String: Int] = [:]
            var priorProviders: [String: Int] = [:]
            if let previousStart {
                let priorDay = plan.day(previousStart)
                let elapsed = calendar.dateComponents([.day], from: start, to: plan.midnight).day ?? 0
                let endDay = plan.day(calendar.date(byAdding: .day, value: elapsed, to: previousStart)!)
                for row in days where row.day >= priorDay && row.day < startDay && row.day <= endDay {
                    priorModels[row.key, default: 0] += row.tokens
                    priorProviders[row.provider.id, default: 0] += row.tokens
                }
            }
            var indices: [String: Int] = [:]
            if !hourly {
                for offset in 0..<count {
                    indices[plan.day(calendar.date(byAdding: .day, value: offset, to: start)!)] = offset
                }
            }
            let hours = window == .hours ? rollingHours : todayHours
            let groupedHours = hourly ? Dictionary(grouping: hours, by: \.key) : [:]
            let grouped = Dictionary(grouping: current, by: \.key)
            var models: [ModelUsage] = []
            for (key, items) in grouped {
                let first = items[0]
                var buckets = Array(repeating: 0, count: count)
                let distribution = hourly ? groupedHours[key, default: []] : items
                for row in distribution {
                    let index = hourly ? row.hourStart.map { Int($0.timeIntervalSince(start) / 3600) } : indices[row.day]
                    if let index, buckets.indices.contains(index) { buckets[index] += row.tokens }
                }
                let costs = items.compactMap(\.cost)
                let tokens = items.reduce(0) { $0 + $1.tokens }
                // 两次扫描之间有新记录时，不能把不完整的小时分布冒充全天账本。
                if hourly && buckets.reduce(0, +) != tokens { buckets = [] }
                let model = ModelUsage(
                    id: key, name: first.model, providerID: first.provider.id, source: first.provider.name,
                    tokenCount: tokens, estimatedCostUSD: costs.isEmpty ? nil : costs.reduce(0, +),
                    requestCount: items.reduce(0) { $0 + $1.records }, bucketTokens: buckets,
                    inputTokens: items.reduce(0) { $0 + $1.input }, outputTokens: items.reduce(0) { $0 + $1.output },
                    cacheReadTokens: items.reduce(0) { $0 + $1.read }, cacheWriteTokens: items.reduce(0) { $0 + $1.write },
                    reasoningTokens: items.reduce(0) { $0 + $1.reasoning },
                    previousTokenCount: previousStart == nil ? nil : priorModels[key, default: 0],
                    unpricedRecords: items.reduce(0) { $0 + $1.unpriced }
                )
                models.append(model)
            }
            models.sort { $0.tokenCount == $1.tokenCount ? $0.id < $1.id : $0.tokenCount > $1.tokenCount }
            return UsageSummary(period: period, models: models,
                                previousTokenCount: previousStart == nil ? nil : priorProviders.values.reduce(0, +),
                                previousByProvider: previousStart == nil ? nil : priorProviders,
                                window: window, bucketStart: start, timeZone: calendar.timeZone.identifier)
        }
        periods = UsagePeriod.allCases.map { period in
            let unit: Calendar.Component = switch period {
            case .today: .day
            case .week: .weekOfYear
            case .month: .month
            }
            let interval = calendar.dateInterval(of: unit, for: plan.now)!
            let count = period == .today ? Int(ceil(interval.duration / 3600)) :
                calendar.dateComponents([.day], from: interval.start, to: interval.end).day!
            return summary(period: period, start: interval.start, count: count,
                           previousStart: calendar.date(byAdding: unit, value: -1, to: interval.start))
        }
        windows = T3UsageWindow.allCases.compactMap { window in
            if window == .hours {
                guard rolling != nil else { return nil }
                return summary(period: .today, start: plan.rollingStart, count: 24, window: window)
            }
            let start = calendar.date(byAdding: .day, value: 1 - window.rawValue, to: plan.midnight)!
            return summary(period: .month, start: start, count: window.rawValue, window: window)
        }
    }

    private static let directChatProviderID = "chat-direct"

    private func keepsLocalModel(id: String, provider: String) -> Bool {
        !id.hasPrefix("t3:") && provider == Self.directChatProviderID
    }

    func merge(_ base: DashboardSnapshot?, accounts: [ProviderAccount]) -> DashboardSnapshot {
        let usage = periods.map { t3 in
            guard let local = base?.usage.first(where: { $0.period == t3.period }) else { return t3 }
            let extra = local.models.filter { keepsLocalModel(id: $0.id, provider: $0.providerID) }
            var previous = t3.previousByProvider ?? [:]
            for (key, value) in local.previousByProvider ?? [:] where key == Self.directChatProviderID {
                previous[key, default: 0] += value
            }
            var result = t3
            result.models += extra
            result.previousByProvider = previous
            result.previousTokenCount = previous.values.reduce(0, +)
            return result
        }
        func independent(_ activity: DailyActivity?) -> DailyActivity? {
            guard let activity else { return nil }
            let days = activity.days.compactMap { day -> ActivityDay? in
                let models = day.models.filter { keepsLocalModel(id: $0.id, provider: $0.providerID) }
                return models.isEmpty ? nil : ActivityDay(date: day.date, models: models)
            }
            return DailyActivity(startDate: activity.startDate, endDate: activity.endDate, days: days)
        }
        let activity = daily.retainingHistory(from: independent(base?.dailyActivity))
        let history = activity.retainingHistory(from: independent(base?.monthlyActivity))
        return DashboardSnapshot(generatedAt: max(asOf, base?.generatedAt ?? .distantPast), isDemo: false,
                                 accounts: accounts, balances: base?.balances ?? [], usage: usage, dailyActivity: activity,
                                 isStale: base?.isStale, kiroUsage: base?.kiroUsage, matchKeys: base?.matchKeys,
                                 monthlyActivity: history, timeZone: zone, refreshingSources: base?.refreshingSources,
                                 staleSources: base?.staleSources, t3Windows: windows)
    }
}

@MainActor @Observable
final class T3UsageStore {
    static let shared = T3UsageStore()
    nonisolated static let providerID = "t3"

    private struct Cache: Codable, Sendable {
        var ledger: T3UsageLedger?
        var accounts: [ProviderAccount]
        var savedAt: Date?
        var localCodexAccounts: [ProviderAccount]? = nil
    }

    private let directory: URL
    private var activeHost: String
    private var ledger: T3UsageLedger?
    var pricingInfo: T3UsagePricingInfo? { ledger?.pricing }
    var unpricedModels: [T3UnpricedModel] { ledger?.unpricedModels ?? [] }
    private var providerAccounts: [ProviderAccount] = []
    private(set) var localCodexAccounts: [ProviderAccount] = []
    private(set) var localCodexAvailable: Bool? = nil
    private(set) var localCodexError: String? = nil
    private(set) var isCheckingLocalCodex = false
    private var lastRefresh: Date?
    private var failed = false
    @ObservationIgnored private let cacheQueue = DispatchQueue(label: "TokenBoard.usage.cache", qos: .utility)
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var forceRequested = false
    @ObservationIgnored private var forcing = false
    @ObservationIgnored private var quotaTask: Task<Void, Never>?
    @ObservationIgnored private var usageAccountsTask: Task<Void, Never>?
    @ObservationIgnored private var followUp: Task<Void, Never>?
    @ObservationIgnored var onAccountsChanged: (() -> Void)?

    var useLocalCodexGateway: Bool {
        #if TOKENBOARD_SNAPSHOT_CHECKS
        return false
        #else
        return SharedStorage.preferences.bool(forKey: BoardPreference.useLocalCodexGateway)
        #endif
    }

    nonisolated static func isCodexAccountID(_ id: String) -> Bool {
        let base = id.lowercased().split(separator: "@", maxSplits: 1).first.map(String.init) ?? id.lowercased()
        return base == "codex" || base.hasPrefix("codex-") || base.hasPrefix("codex_")
    }

    private static var host: String {
        let environment = T3Settings.environmentId
        return environment.isEmpty ? T3Settings.baseURLText : environment
    }

    // 仅报告当前主机本轮读取的结果。缓存变旧可以提示刷新，但不代表最近一次请求失败。
    var refreshFailed: Bool {
        failed && !activeHost.isEmpty && activeHost == Self.host
    }

    private var file: URL {
        directory.appending(path: "t3-usage-" + usageDigest(activeHost) + ".json")
    }

    init(directory: URL = .applicationSupportDirectory) {
        self.directory = directory
        activeHost = Self.host
        restore()
    }

    private func restore() {
        guard !activeHost.isEmpty else { return }
        if let data = try? Data(contentsOf: file), let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            ledger = cache.ledger
            providerAccounts = cache.accounts
            localCodexAccounts = cache.localCodexAccounts ?? []
            lastRefresh = cache.savedAt
        }
        let current = generation
        usageAccountsTask = Task { [weak self] in
            let stream = T3CodeBackend.shared.observeUsageAccounts()
            for await accounts in stream {
                guard let self, self.isCurrent(current) else { break }
                // 仅完整、有效的 providers 列表会发送事件，空数组表示额度已移除。
                self.updateAccounts(accounts)
            }
        }
    }

    private func isCurrent(_ current: Int) -> Bool {
        generation == current && activeHost == Self.host && !Task.isCancelled
    }

    private func updateAccounts(_ accounts: [ProviderAccount]) {
        guard providerAccounts != accounts else { return }
        providerAccounts = accounts
        save()
        onAccountsChanged?()
    }

    private func refreshQuotaAndWait(_ current: Int) async {
        if let existing = quotaTask {
            await existing.value
            return
        }
        let task = Task { [weak self] in
            // 失败或断线不等于服务端清空额度。强刷结束后只接受已确认的配置。
            _ = await T3CodeBackend.shared.fetchProviderUsageAccounts(forceRefresh: true)
            let config = try? await T3CodeBackend.shared.usageConfiguration()
            guard let self, self.isCurrent(current) else { return }
            self.quotaTask = nil
            if let config { self.updateAccounts(T3Mapping.usageLimitAccounts(config: config)) }
        }
        quotaTask = task
        await task.value
    }

    @discardableResult
    func refreshLocalCodexQuota(force: Bool = false) async -> Bool {
        #if TOKENBOARD_SNAPSHOT_CHECKS || WIDGET_EXTENSION
        return false
        #else
        guard ConnectionSettings.configured else {
            localCodexAvailable = false
            localCodexError = "尚未配置 Mac 网关（tbcode）"
            return false
        }
        isCheckingLocalCodex = true
        defer { isCheckingLocalCodex = false }
        do {
            let response = try await BalanceSourcesClient.shared.fetchCodexLocalQuota(force: force)
            localCodexAvailable = response.available
            localCodexError = response.error
            if !response.accounts.isEmpty {
                let tagged = response.accounts.map { account -> ProviderAccount in
                    var copy = account
                    copy.quotaSource = .gateway
                    return copy
                }
                if localCodexAccounts != tagged {
                    localCodexAccounts = tagged
                    save()
                    onAccountsChanged?()
                }
            } else if response.available {
                localCodexAvailable = false
                localCodexError = response.error ?? "本地网关未返回 Codex 额度窗口"
            }
            return localCodexAvailable == true
        } catch is CancellationError {
            return localCodexAvailable == true
        } catch BalanceSourcesError.httpStatus(let code, let detail) {
            localCodexAvailable = false
            if code == 404 {
                localCodexError = "Mac 网关暂未提供 Codex 额度接口（请重启 tbcode）"
            } else if code == 401 {
                localCodexError = "Mac 网关鉴权失败，请检查令牌"
            } else {
                localCodexError = detail.isEmpty ? "请求失败（HTTP \(code)）" : detail
            }
            return false
        } catch {
            localCodexAvailable = false
            localCodexError = "无法连接到 Mac 网关（tbcode）"
            return false
        }
        #endif
    }

    func refresh(force: Bool = false, zone: TimeZone = .current) async {
        if activeHost != Self.host {
            reset()
            activeHost = Self.host
            restore()
        }
        let localCodexEnabled = useLocalCodexGateway
        guard !activeHost.isEmpty, T3Settings.isConfigured else {
            failed = false
            if localCodexEnabled {
                _ = await refreshLocalCodexQuota(force: force)
            }
            return
        }
        if let refreshTask {
            if force && !forcing { forceRequested = true }
            await refreshTask.value
            return
        }
        if !force, !failed, ledger?.zone == zone.identifier, let lastRefresh,
           Date().timeIntervalSince(lastRefresh) < 60, Date() >= lastRefresh {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            if calendar.isDateInToday(lastRefresh) {
                if localCodexEnabled {
                    _ = await refreshLocalCodexQuota(force: false)
                }
                return
            }
        }
        let current = generation
        forcing = force
        forceRequested = false
        followUp?.cancel()
        let task = Task { [self] in
            if localCodexEnabled {
                async let localCodex: Bool = refreshLocalCodexQuota(force: force)
                await load(current, force: force, zone: zone)
                _ = await localCodex
            } else {
                await load(current, force: force, zone: zone)
            }
            guard isCurrent(current) else { return }
            if forceRequested {
                forcing = true
                followUp?.cancel()
                if localCodexEnabled {
                    async let localCodex: Bool = refreshLocalCodexQuota(force: true)
                    await load(current, force: true, zone: zone)
                    _ = await localCodex
                } else {
                    await load(current, force: true, zone: zone)
                }
            }
            if generation == current { refreshTask = nil }
        }
        refreshTask = task
        await task.value
    }

    private func load(_ current: Int, force: Bool, zone: TimeZone) async {
        do {
            let config = try await T3CodeBackend.shared.usageConfiguration()
            guard isCurrent(current) else { return }
            updateAccounts(T3Mapping.usageLimitAccounts(config: config))
            if force {
                async let quotaRefresh: Void = refreshQuotaAndWait(current)
                try await read(current, config: config, force: force, zone: zone) { payload in
                    try await T3CodeBackend.shared.fetchUsageSummary(payload: payload)
                }
                await quotaRefresh
            } else {
                try await read(current, config: config, force: force, zone: zone) { payload in
                    try await T3CodeBackend.shared.fetchUsageSummary(payload: payload)
                }
            }
            return
        } catch {
            guard isCurrent(current) else { return }
        }

        // 保留仅能用单次连接读取的旧主机路径，仍先取同一台主机的筛选配置。
        if let token = try? T3Settings.token() {
            for candidate in T3Settings.candidateURLs {
                guard isCurrent(current) else { return }
                guard let url = URL(string: candidate) else { continue }
                let client = T3Client(credentials: T3Credentials(baseURL: url, accessToken: token))
                do {
                    try await client.connect()
                    if force {
                        _ = try? await client.call(
                            "server.refreshProviders",
                            payload: .object(["limitsOnly": .bool(true), "fresh": .bool(true)])
                        )
                    }
                    let raw = try await client.call("server.getConfig", payload: .object([:]))
                    let config = raw.field("config") ?? raw
                    if isCurrent(current), config.field("providers")?.arrayValue != nil {
                        updateAccounts(T3Mapping.usageLimitAccounts(config: config))
                    }
                    try await read(current, config: config, force: force, zone: zone) { payload in
                        try await client.call("server.getUsageSummary", payload: payload)
                    }
                    await client.disconnect()
                    return
                } catch {
                    await client.disconnect()
                }
            }
        }
        if isCurrent(current) { failed = true }
    }

    private typealias Fetch = @Sendable (CodeJSONValue) async throws -> CodeJSONValue

    private nonisolated static func checked(_ request: CodeJSONValue, fetch: Fetch) async throws -> CodeJSONValue {
        let response = try await fetch(request)
        guard response.field("buckets")?.arrayValue != nil, response.t3Bool("notModified") != true,
              response.t3String("timeZone").map({ $0 == request.t3String("timeZone") }) ?? true,
              response.t3String("sinceDay").map({ $0 == request.t3String("sinceDay") }) ?? true,
              response.t3String("untilDay").map({ $0 == request.t3String("untilDay") }) ?? true else {
            throw ConnectionError.invalidData
        }
        return response
    }

    private nonisolated static func hourly(_ requests: [CodeJSONValue], fetch: Fetch) async throws -> [CodeJSONValue] {
        var responses: [CodeJSONValue] = []
        for request in requests { responses.append(try await checked(request, fetch: fetch)) }
        return responses
    }

    private func read(_ current: Int, config: CodeJSONValue, force: Bool, zone: TimeZone,
                      fetch: @escaping Fetch) async throws {
        let plan = T3UsagePlan(now: .now, zone: zone, config: config, force: force)
        async let daily = Self.checked(plan.daily, fetch: fetch)
        async let hourly = Self.hourly(plan.today, fetch: fetch)
        let day = try await daily
        let today = try? await hourly
        guard isCurrent(current) else { return }
        let result = await Task.detached(priority: .userInitiated) {
            T3UsageLedger(plan: plan, config: config, day: day, today: today, rolling: nil)
        }.value
        guard isCurrent(current) else { return }
        ledger = result
        lastRefresh = result.incomplete ? nil : plan.now
        failed = result.incomplete
        save()
        onAccountsChanged?()
        if !force, ([day] + (today ?? [])).contains(where: {
            $0.t3Array("sources").contains { $0.t3Bool("refreshing") == true }
        }) {
            followUp = Task { [weak self] in
                // 有来源仍在采集时仅补一次等待完成的查询。
                try? await self?.read(current, config: config, force: true, zone: zone, fetch: { payload in
                    try await T3CodeBackend.shared.fetchUsageSummary(payload: payload)
                })
            }
        }
    }

    private func reset() {
        generation += 1
        quotaTask?.cancel()
        quotaTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        followUp?.cancel()
        followUp = nil
        usageAccountsTask?.cancel()
        usageAccountsTask = nil
        ledger = nil
        providerAccounts = []
        localCodexAccounts = []
        lastRefresh = nil
        failed = false
    }

    func clear() {
        let oldFile = file
        reset()
        activeHost = ""
        cacheQueue.async { try? FileManager.default.removeItem(at: oldFile) }
        onAccountsChanged?()
    }

    private func save() {
        let cache = Cache(
            ledger: ledger,
            accounts: providerAccounts,
            savedAt: lastRefresh,
            localCodexAccounts: localCodexAccounts.isEmpty ? nil : localCodexAccounts
        )
        cacheQueue.async { [file] in
            guard let data = try? JSONEncoder().encode(cache) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    static func mergedAccounts(_ local: [ProviderAccount], _ incoming: [ProviderAccount], now: Date) -> [ProviderAccount] {
        mergeAccounts(local, incoming, now: now, excludeIncomingCodex: false)
    }

    static func mergeAccounts(
        _ local: [ProviderAccount],
        _ incoming: [ProviderAccount],
        now: Date,
        excludeIncomingCodex: Bool
    ) -> [ProviderAccount] {
        let filteredIncoming = excludeIncomingCodex
            ? incoming.filter { !isCodexAccountID($0.id) }
            : incoming
        func valid(_ value: ProviderAccount) -> ProviderAccount {
            let windows = value.windows.filter {
                (0...1).contains($0.remaining) && ($0.resetAt.map { $0 > now } ?? true)
            }
            guard windows.count != value.windows.count else { return value }
            return ProviderAccount(id: value.id, name: value.name, plan: value.plan, symbol: value.symbol,
                                   windows: windows, observedAt: value.observedAt, resetCredits: value.resetCredits,
                                   statusCode: windows.isEmpty ? "upstream_expired" : value.statusCode,
                                   statusMessage: windows.isEmpty ? "额度窗口已过期，等待更新" : value.statusMessage)
        }
        var output: [ProviderAccount] = []
        for (index, value) in (local + filteredIncoming).enumerated() {
            var account = valid(value)
            // 同名服务可能同时存在于网关和 T3，来源随最终入选的整条额度记录保留。
            account.quotaSource = index < local.count ? (value.quotaSource ?? .gateway) : .t3
            guard let index = output.firstIndex(where: { $0.id == account.id }) else {
                output.append(account)
                continue
            }
            let old = output[index]
            if account.windows.isEmpty != old.windows.isEmpty {
                if !account.windows.isEmpty { output[index] = account }
                continue
            }
            if (account.observedAt ?? .distantPast) >= (old.observedAt ?? .distantPast) {
                var newer = account
                newer.resetCredits = newer.resetCredits ?? old.resetCredits
                output[index] = newer
            }
        }
        return output
    }

    func merge(with remote: DashboardSnapshot?, now: Date = .now) -> DashboardSnapshot? {
        guard remote?.isDemo != true else { return remote }
        let current = activeHost == Self.host && !activeHost.isEmpty
        let localCodexEnabled = useLocalCodexGateway
        let localAccounts: [ProviderAccount]
        if localCodexEnabled {
            let nonCodexLocal = (remote?.accounts ?? []).filter { !Self.isCodexAccountID($0.id) }
            localAccounts = nonCodexLocal + localCodexAccounts.map { account in
                var tagged = account
                tagged.quotaSource = .gateway
                return tagged
            }
        } else {
            localAccounts = remote?.accounts ?? []
        }
        let accounts = Self.mergeAccounts(
            localAccounts,
            current ? providerAccounts : [],
            now: now,
            excludeIncomingCodex: localCodexEnabled
        )
        // 没有账本时保留已读到的额度、直连用量和余额，避免把部分成功误判为整页失败。
        var result: DashboardSnapshot
        var stale = current && failed
        if current, let ledger {
            result = ledger.merge(remote, accounts: accounts)
            stale = stale || ledger.incomplete || now.timeIntervalSince(ledger.asOf) > 300
        } else if let base = remote {
            result = base.accounts == accounts ? base : DashboardSnapshot(
                generatedAt: base.generatedAt, isDemo: base.isDemo, accounts: accounts,
                balances: base.balances, usage: base.usage, dailyActivity: base.dailyActivity,
                isStale: base.isStale, kiroUsage: base.kiroUsage, matchKeys: base.matchKeys,
                monthlyActivity: base.monthlyActivity, timeZone: base.timeZone,
                refreshingSources: base.refreshingSources, staleSources: base.staleSources)
        } else {
            guard !accounts.isEmpty else { return nil }
            result = DashboardSnapshot(generatedAt: accounts.compactMap(\.observedAt).max() ?? now,
                                       isDemo: false, accounts: accounts, balances: [], usage: [])
        }
        if stale, result.staleSources?.contains(Self.providerID) != true {
            result.staleSources = (result.staleSources ?? []) + [Self.providerID]
        }
        if localCodexEnabled, (localCodexAccounts.isEmpty || localCodexAvailable == false),
           result.staleSources?.contains("codex") != true {
            result.staleSources = (result.staleSources ?? []) + ["codex"]
        }
        return result
    }
}

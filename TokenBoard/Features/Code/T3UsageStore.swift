import Foundation
import Observation

/// T3 用量：直接读 Mac 上 T3 的 server.getUsageSummary，按实际 CLI 细分合并进用量页。
@MainActor @Observable
final class T3UsageStore {
    static let shared = T3UsageStore()
    nonisolated static let providerID = "t3"
    private nonisolated static let source = "T3"

    private struct Row {
        let day: String
        let hour: Int?
        let key: String
        let providerID: String
        let source: String
        let model: String
        let tokens: Int
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheWrite: Int
        let reasoning: Int
        let cost: Double?
        let records: Int
    }

    private struct Cache: Codable, Sendable {
        var day: [CodeJSONValue]
        var hour: [CodeJSONValue]
        var accounts: [ProviderAccount]? = nil
        var savedAt: Date
    }

    private let file = URL.applicationSupportDirectory.appending(path: "t3-usage.json")
    private var dayBuckets: [CodeJSONValue] = []
    private var hourBuckets: [CodeJSONValue] = []
    private var dayRows: [Row] = []
    private var hourRows: [Row] = []
    private var providerAccounts: [ProviderAccount] = []
    private var lastRefresh: Date?
    @ObservationIgnored private let cacheQueue = DispatchQueue(label: "TokenBoard.usage.cache", qos: .utility)
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var quotaTask: Task<Void, Never>?
    @ObservationIgnored var onAccountsChanged: (() -> Void)?
    private var refreshing = false
    private var usageAccountsTask: Task<Void, Never>?

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.firstWeekday = 2
        return calendar
    }

    private var dayFormatter: DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }

    init() {
        if let data = try? Data(contentsOf: file), let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            apply(day: cache.day, hour: cache.hour, accounts: cache.accounts)
            lastRefresh = cache.day.isEmpty || cache.savedAt == .distantPast ? nil : cache.savedAt
        }
        startObservingUsageAccounts()
    }

    private func startObservingUsageAccounts() {
        usageAccountsTask?.cancel()
        usageAccountsTask = Task { [weak self] in
            let stream = T3CodeBackend.shared.observeUsageAccounts()
            for await accounts in stream {
                guard !Task.isCancelled, let self else { break }
                guard !accounts.isEmpty else { continue }
                self.updateAccounts(accounts)
            }
        }
    }

    private func updateAccounts(_ accounts: [ProviderAccount]) {
        guard !accounts.isEmpty, providerAccounts != accounts else { return }
        providerAccounts = accounts
        // 额度推送不代表用量已刷新，不能延长账本缓存有效期。
        save()
        onAccountsChanged?()
    }

    private func refreshAccounts(force: Bool) {
        guard quotaTask == nil else { return }
        let current = generation
        quotaTask = Task { [weak self] in
            let accounts = await T3CodeBackend.shared.fetchProviderUsageAccounts(forceRefresh: force)
            guard let self, self.generation == current, !Task.isCancelled else { return }
            self.quotaTask = nil
            self.updateAccounts(accounts)
        }
    }

    private func apply(day: [CodeJSONValue], hour: [CodeJSONValue], accounts: [ProviderAccount]? = nil) {
        dayBuckets = day
        hourBuckets = hour
        dayRows = day.compactMap(row)
        hourRows = hour.compactMap(row)
        if let accounts {
            providerAccounts = accounts
        }
    }

    // MARK: - 读取

    func refresh(force: Bool = false) async {
        guard T3Settings.isConfigured, !refreshing else { return }
        if !force, let lastRefresh, Date().timeIntervalSince(lastRefresh) < 60 { return }
        let current = generation
        refreshAccounts(force: force)
        refreshing = true
        defer { refreshing = false }
        let now = Date()
        let today = dayFormatter.string(from: now)
        let since = dayFormatter.string(from: calendar.date(byAdding: .day, value: -181, to: now) ?? now)
        let timeZone = TimeZone.current.identifier
        let sinceTime = Self.plainISO.string(from: calendar.startOfDay(for: now))
        let untilTime = Self.plainISO.string(from: now)

        let dayPayload = summaryPayload(
            since: since,
            until: today,
            timeZone: timeZone,
            resolution: "day",
            awaitRefresh: force
        )
        let hourPayload = summaryPayload(
            since: today,
            until: today,
            timeZone: timeZone,
            resolution: "hour",
            sinceTime: sinceTime,
            untilTime: untilTime,
            awaitRefresh: force
        )

        // 额度查询独立进行。日、小时汇总可用时立即发布，小时查询失败保留当天已知数据。
        do {
            async let dayCall = T3CodeBackend.shared.fetchUsageSummary(payload: dayPayload)
            async let hourCall = T3CodeBackend.shared.fetchUsageSummary(payload: hourPayload)
            let day = try await dayCall.t3Array("buckets")
            let hour = try? await hourCall.t3Array("buckets")
            guard generation == current, !Task.isCancelled else { return }
            apply(day: day, hour: hour ?? hourBuckets.filter { $0.t3String("day") == today })
            lastRefresh = hour == nil ? nil : Date()
            save()
            return
        } catch {
            guard generation == current, !Task.isCancelled else { return }
        }

        guard let token = try? T3Settings.token() else { return }
        for candidate in T3Settings.candidateURLs {
            guard generation == current, !Task.isCancelled else { return }
            guard let url = URL(string: candidate) else { continue }
            let client = T3Client(credentials: T3Credentials(baseURL: url, accessToken: token))
            do {
                try await client.connect()
                async let dayCall = client.call("server.getUsageSummary", payload: dayPayload)
                async let hourCall = client.call("server.getUsageSummary", payload: hourPayload)
                async let configCall = client.call("server.getConfig", payload: .object([:]))
                let day = try await dayCall.t3Array("buckets")
                let hour = try? await hourCall.t3Array("buckets")
                let configValue = try? await configCall
                let accounts = T3Mapping.usageLimitAccounts(config: configValue?.field("config") ?? configValue)
                await client.disconnect()
                guard generation == current, !Task.isCancelled else { return }
                apply(day: day, hour: hour ?? hourBuckets.filter { $0.t3String("day") == today },
                      accounts: accounts.isEmpty ? nil : accounts)
                lastRefresh = hour == nil ? nil : Date()
                save()
                return
            } catch {
                await client.disconnect()
            }
        }
    }

    private func summaryPayload(
        since: String,
        until: String,
        timeZone: String,
        resolution: String,
        sinceTime: String? = nil,
        untilTime: String? = nil,
        awaitRefresh: Bool = false
    ) -> CodeJSONValue {
        var payload: [String: CodeJSONValue] = [
            "sinceDay": .string(since),
            "untilDay": .string(until),
            "timeZone": .string(timeZone),
            "resolution": .string(resolution),
        ]
        // 按小时查必须同时给出具体时刻，否则 T3 直接报错。
        if let sinceTime { payload["sinceTime"] = .string(sinceTime) }
        if let untilTime { payload["untilTime"] = .string(untilTime) }
        if awaitRefresh { payload["awaitRefresh"] = .bool(true) }
        return .object(payload)
    }

    func clear() {
        generation += 1
        quotaTask?.cancel()
        quotaTask = nil
        dayBuckets = []
        hourBuckets = []
        dayRows = []
        hourRows = []
        providerAccounts = []
        lastRefresh = nil
        cacheQueue.async { [file] in try? FileManager.default.removeItem(at: file) }
    }

    private func save() {
        let cache = Cache(day: dayBuckets, hour: hourBuckets, accounts: providerAccounts,
                          savedAt: lastRefresh ?? .distantPast)
        cacheQueue.async { [file] in
            guard let data = try? JSONEncoder().encode(cache) else { return }
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    // MARK: - 合并

    func merge(with remote: DashboardSnapshot?, now: Date = .now) -> DashboardSnapshot? {
        guard remote?.isDemo != true else { return remote }
        guard !dayRows.isEmpty || !providerAccounts.isEmpty else { return remote }
        let resolvedGeneratedAt = remote?.generatedAt ?? lastRefresh ?? providerAccounts.compactMap(\.observedAt).max() ?? now
        var mergedAccounts = remote?.accounts ?? []
        for account in providerAccounts {
            if let index = mergedAccounts.firstIndex(where: { $0.id.caseInsensitiveCompare(account.id) == .orderedSame }) {
                let old = mergedAccounts[index]
                if !account.windows.isEmpty && (old.windows.isEmpty || (remote?.isStale == true && (account.observedAt ?? .distantPast) > (old.observedAt ?? .distantPast))) {
                    mergedAccounts[index] = account
                }
            } else {
                mergedAccounts.append(account)
            }
        }
        // 当 tbcode 与 T3 同时配对时，按 providerID 去重，避免 Codex / Claude Code 等被双重累计。
        var remoteProviders = Set<String>()
        if let remote {
            for model in remote.usage.flatMap(\.models) {
                remoteProviders.insert(model.providerID.lowercased())
            }
            for model in remote.dailyActivity?.days.flatMap(\.models) ?? [] {
                remoteProviders.insert(model.providerID.lowercased())
            }
        }
        let uniqueDayRows = remoteProviders.isEmpty
            ? dayRows
            : dayRows.filter { !remoteProviders.contains($0.providerID.lowercased()) }
        let uniqueHourRows = remoteProviders.isEmpty
            ? hourRows
            : hourRows.filter { !remoteProviders.contains($0.providerID.lowercased()) }
        guard !uniqueDayRows.isEmpty else {
            return DashboardSnapshot(
                generatedAt: resolvedGeneratedAt,
                isDemo: false,
                accounts: mergedAccounts,
                balances: remote?.balances ?? [],
                usage: remote?.usage ?? [],
                dailyActivity: remote?.dailyActivity,
                isStale: remote?.isStale,
                kiroUsage: remote?.kiroUsage,
                matchKeys: remote?.matchKeys,
                monthlyActivity: remote?.monthlyActivity
            )
        }
        let formatter = dayFormatter
        let today = formatter.string(from: now)

        let usage = UsagePeriod.allCases.map { period in
            let base = remote?.usage.first { $0.period == period }
            let unit: Calendar.Component = switch period {
            case .today: .day
            case .week: .weekOfYear
            case .month: .month
            }
            let start = calendar.dateInterval(of: unit, for: now)?.start ?? now
            let previousStart = calendar.date(byAdding: unit, value: -1, to: start) ?? start
            let previousEnd = min(start, previousStart.addingTimeInterval(now.timeIntervalSince(start)))
            let startDay = formatter.string(from: start)
            let previousStartDay = formatter.string(from: previousStart)
            let previousEndDay = formatter.string(from: previousEnd)
            let count = switch period {
            case .today: 24
            case .week: 7
            case .month: calendar.range(of: .day, in: .month, for: now)?.count ?? 31
            }
            let days = (0..<count).compactMap { offset -> String? in
                guard period != .today else { return nil }
                return formatter.string(from: calendar.date(byAdding: .day, value: offset, to: start) ?? start)
            }
            let current = uniqueDayRows.filter { $0.day >= startDay && $0.day <= today }
            var previousLocal = 0
            var previousByCLI: [String: Int] = [:]
            let models: [ModelUsage] = Dictionary(grouping: current, by: \.key)
                .keys.sorted()
                .compactMap { key in
                    let rows = current.filter { $0.key == key }
                    guard let first = rows.first else { return nil }
                    let previous = uniqueDayRows
                        .filter { $0.key == key && $0.day >= previousStartDay && $0.day <= previousEndDay }
                        .reduce(0) { $0 + $1.tokens }
                    previousLocal += previous
                    previousByCLI[first.providerID, default: 0] += previous
                    var buckets = Array(repeating: 0, count: count)
                    if period == .today {
                        for item in uniqueHourRows where item.key == key {
                            if let hour = item.hour, buckets.indices.contains(hour) { buckets[hour] += item.tokens }
                        }
                    } else {
                        for item in rows {
                            if let index = days.firstIndex(of: item.day), buckets.indices.contains(index) {
                                buckets[index] += item.tokens
                            }
                        }
                    }
                    let costs = rows.compactMap(\.cost)
                    return ModelUsage(
                        id: Self.providerID + ":" + key,
                        name: first.model,
                        providerID: first.providerID,
                        source: first.source,
                        tokenCount: rows.reduce(0) { $0 + $1.tokens },
                        estimatedCostUSD: costs.count == rows.count ? costs.reduce(0, +) : nil,
                        requestCount: rows.reduce(0) { $0 + $1.records },
                        bucketTokens: buckets,
                        inputTokens: rows.reduce(0) { $0 + $1.input },
                        outputTokens: rows.reduce(0) { $0 + $1.output },
                        cacheReadTokens: rows.reduce(0) { $0 + $1.cacheRead },
                        cacheWriteTokens: rows.reduce(0) { $0 + $1.cacheWrite },
                        reasoningTokens: rows.reduce(0) { $0 + $1.reasoning },
                        previousTokenCount: previous
                    )
                }
            var previous = base?.previousByProvider ?? [:]
            for (pid, count) in previousByCLI {
                previous[pid, default: 0] += count
            }
            return UsageSummary(
                period: period,
                models: (base?.models ?? []) + models,
                previousTokenCount: (base?.previousTokenCount ?? 0) + previousLocal,
                previousByProvider: previous
            )
        }

        let firstDay = formatter.string(from: calendar.date(byAdding: .day, value: -181, to: now) ?? now)
        let activity = remote?.dailyActivity
        var days = Dictionary(grouping: activity?.days ?? [], by: \.date).mapValues { $0.flatMap(\.models) }
        for (date, rows) in Dictionary(grouping: uniqueDayRows, by: \.day) where date >= firstDay && date <= today {
            let models = Dictionary(grouping: rows, by: \.key).map { key, items -> DailyModel in
                let costs = items.compactMap(\.cost)
                return DailyModel(
                    id: Self.providerID + ":" + key,
                    name: items[0].model,
                    providerID: items[0].providerID,
                    source: items[0].source,
                    tokenCount: items.reduce(0) { $0 + $1.tokens },
                    requestCount: items.reduce(0) { $0 + $1.records },
                    estimatedCostUSD: costs.count == items.count ? costs.reduce(0, +) : nil
                )
            }
            days[date, default: []].append(contentsOf: models)
        }
        let dailyActivity = DailyActivity(
            startDate: min(activity?.startDate ?? firstDay, firstDay),
            endDate: max(activity?.endDate ?? today, today),
            days: days.keys.sorted().map { ActivityDay(date: $0, models: days[$0, default: []]) }
        )
        return DashboardSnapshot(
            generatedAt: resolvedGeneratedAt,
            isDemo: false,
            accounts: mergedAccounts,
            balances: remote?.balances ?? [],
            usage: usage,
            dailyActivity: dailyActivity,
            isStale: remote?.isStale,
            kiroUsage: remote?.kiroUsage,
            matchKeys: remote?.matchKeys,
            monthlyActivity: dailyActivity.retainingHistory(from: remote?.monthlyActivity)
        )
    }

    // MARK: - 解析

    private func row(_ value: CodeJSONValue) -> Row? {
        guard let day = value.t3String("day"), let model = value.t3String("model") else { return nil }
        let totals = value.field("totals")
        let uncached = totals?.t3Int("uncachedInputTokens") ?? 0
        let cached = totals?.t3Int("cachedInputTokens") ?? 0
        let creation = totals?.t3Int("cacheCreationTokens") ?? 0
        let output = totals?.t3Int("outputTokens") ?? 0
        let rawProvider = value.t3String("provider")
        let resolved = Self.normalizedProvider(rawProvider)
        let priced = value.t3String("costSource") != "unpriced"
        return Row(
            day: day,
            hour: value.t3String("hourStart").flatMap(hour),
            key: resolved.id + ":" + model,
            providerID: resolved.id,
            source: resolved.source,
            model: model,
            tokens: uncached + cached + creation + output,
            input: uncached,
            output: output,
            cacheRead: cached,
            cacheWrite: creation,
            reasoning: totals?.t3Int("reasoningTokens") ?? 0,
            cost: priced ? (value.field("costUsd")?.numberValue ?? 0) : nil,
            records: value.t3Int("records") ?? 0
        )
    }

    private static func normalizedProvider(_ raw: String?) -> (id: String, source: String) {
        let key = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "codex", "openai-codex": return ("codex", "Codex")
        case "claude", "claude-code", "claude_code", "claudeagent": return ("claude-code", "Claude Code")
        case "pi": return ("pi", "Pi")
        case "antigravity", "agy": return ("antigravity", "Antigravity")
        case "grok": return ("grok", "Grok")
        case "cursor", "grok-build", "grokbuild": return ("cursor", "Grok Build")
        case "kiro", "kiro-cli": return ("kiro", "Kiro")
        case "opencode", "opencode-v2": return ("opencode", "OpenCode")
        case "muse": return ("muse", "Muse Code")
        case "fx": return ("fx", "fx")
        case "workbuddy": return ("workbuddy", "WorkBuddy")
        case "deepseek": return ("deepseek", "DeepSeek")
        case "kimi", "moonshot": return ("kimi", "Kimi")
        case "openrouter": return ("openrouter", "OpenRouter")
        case "": return (Self.providerID, Self.source)
        default:
            if key.contains("codex") { return ("codex", "Codex") }
            if key.contains("claude") { return ("claude-code", "Claude Code") }
            if key.contains("antigravity") || key.hasPrefix("agy-") || key.hasPrefix("agy_") { return ("antigravity", "Antigravity") }
            if key.contains("grok-build") || key.contains("grokbuild") || key.contains("cursor") { return ("cursor", "Grok Build") }
            if key.contains("grok") { return ("grok", "Grok") }
            if key.contains("opencode") { return ("opencode", "OpenCode") }
            if key.contains("kiro") { return ("kiro", "Kiro") }
            if key.contains("muse") { return ("muse", "Muse Code") }
            if key.hasPrefix("pi-") || key.hasPrefix("pi_") || key.hasSuffix("-pi") { return ("pi", "Pi") }
            return (key, CodeHarnessIconAsset.displayName(engine: key))
        }
    }

    private static let plainISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let fractionalISO: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private func hour(_ raw: String) -> Int? {
        guard let date = Self.plainISO.date(from: raw) ?? Self.fractionalISO.date(from: raw) else { return nil }
        return calendar.component(.hour, from: date)
    }
}

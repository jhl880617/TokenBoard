import Foundation

// 独立编译测试，所有连接均指向内存样本。
enum ClaudeDateParser {
    static func parse(_ value: String) -> Date? { try? Date(value, strategy: .iso8601) }
}

@MainActor enum T3Settings {
    static var environmentId = "test-host-a"
    static var baseURLText = ""
    static var isConfigured = true
    static var candidateURLs: [String] { [] }
    static func token() throws -> String { throw ConnectionError.invalid }
}

struct T3Credentials { let baseURL: URL; let accessToken: String }
actor T3Client {
    init(credentials: T3Credentials) {}
    func connect() throws { throw ConnectionError.invalid }
    func call(_ method: String, payload: CodeJSONValue) throws -> CodeJSONValue { throw ConnectionError.invalid }
    func disconnect() {}
}

actor T3CodeBackend {
    enum Summary { case normal, empty, unavailable }
    static let shared = T3CodeBackend()
    var config: CodeJSONValue = .object(["providers": .array([])])
    var requests: [CodeJSONValue] = []
    var fail = false
    var pending = false
    var summary = Summary.normal
    var quotaCalls = 0
    func setup(_ config: CodeJSONValue, fail: Bool = false, pending: Bool = false, summary: Summary = .normal) {
        self.config = config
        self.fail = fail
        self.pending = pending
        self.summary = summary
        requests = []
        quotaCalls = 0
    }
    nonisolated func observeUsageAccounts() -> AsyncStream<[ProviderAccount]> { AsyncStream { $0.finish() } }
    func usageConfiguration() throws -> CodeJSONValue {
        if fail { throw ConnectionError.invalid }
        return config
    }
    func fetchProviderUsageAccounts(forceRefresh: Bool) -> [ProviderAccount] {
        if forceRefresh { quotaCalls += 1 }
        return []
    }
    func fetchUsageSummary(payload: CodeJSONValue) async throws -> CodeJSONValue {
        requests.append(payload)
        if fail || summary == .unavailable { throw ConnectionError.invalid }
        try await Task.sleep(for: .milliseconds(10))
        let refreshing = pending && payload.t3Bool("awaitRefresh") != true
        let source = CodeJSONValue.object([
            "fingerprint": .object(["provider": .string("codex"), "resolvedHomePath": .string("/sample")]),
            "status": .string("ok"), "refreshing": .bool(refreshing)
        ])
        let bucket = CodeJSONValue.object([
            "provider": .string("codex"), "day": payload.field("untilDay")!,
            "model": .string("demo"), "totals": .object(["uncachedInputTokens": .int(refreshing ? 1 : 2)]),
            "hourStart": payload.field("sinceTime") ?? .null, "records": .int(1), "costUsd": .int(0)
        ])
        return .object(["sources": .array([source]), "buckets": .array(summary == .empty ? [] : [bucket])])
    }
}

private actor PartialProbe: SnapshotRepository {
    var calls: [Bool] = []
    var settled = 0
    func fetchSnapshot() async throws -> DashboardSnapshot { try await fetchSnapshot(force: false) }
    func fetchSnapshot(force: Bool) async throws -> DashboardSnapshot {
        calls.append(force)
        try await Task.sleep(for: .milliseconds(20))
        return DashboardSnapshot(generatedAt: .now, isDemo: false, accounts: [], balances: [], usage: [],
                                 refreshingSources: ["quota:slow"])
    }
    func fetchSettledSnapshot() async throws -> DashboardSnapshot {
        settled += 1
        try await Task.sleep(for: .milliseconds(40))
        return DashboardSnapshot(generatedAt: .now, isDemo: false, accounts: [], balances: [], usage: [])
    }
}

@main struct T3UsageChecks {
    static func json(_ string: String) throws -> CodeJSONValue {
        try JSONDecoder().decode(CodeJSONValue.self, from: Data(string.utf8))
    }

    static let now = try! Date("2026-12-14T02:22:45Z", strategy: .iso8601)
    static let zone = TimeZone(identifier: "Asia/Shanghai")!
    static let config = try! json(#"""
    {
      "providers":[{"instanceId":"codex","driver":"codex"},
                   {"instanceId":"work#1","driver":"codex","displayName":"工作"},
                   {"instanceId":"claude","driver":"claude"}],
      "settings":{"usageModelFilter":{"exclude":[{"provider":"codex","model":"hidden"}]},
                  "providerInstances":{"codex":{"config":{"homePath":"/sample/a"}},
                                       "work#1":{"config":{"homePath":"/sample/b"}}}}
    }
    """#)

    static func bucket(_ provider: String, _ path: String, _ model: String, _ day: String,
                       _ counts: [Int], _ cost: Double?, partial: Bool = false) -> CodeJSONValue {
        .object([
            "provider": .string(provider), "sourcePath": .string(path), "model": .string(model), "day": .string(day),
            "totals": .object(["uncachedInputTokens": .int(counts[0]), "cachedInputTokens": .int(counts[1]),
                               "cacheCreationTokens": .int(counts[2]), "outputTokens": .int(counts[3]),
                               "reasoningTokens": .int(counts[4])]),
            "costSource": .string(cost == nil ? "unpriced" : "modelPriced"), "costUsd": .double(cost ?? 0),
            "records": .int(partial ? 2 : 1), "unpricedRecords": .int(partial || cost == nil ? 1 : 0),
            "unpricedTokens": .int(partial || cost == nil ? counts[0] + counts[1] + counts[2] + counts[3] : 0)
        ])
    }

    static func timed(_ row: CodeJSONValue, _ time: String) -> CodeJSONValue {
        var fields = row.objectValue!
        fields["hourStart"] = .string(time)
        return .object(fields)
    }

    static func fixture(_ buckets: [CodeJSONValue]) -> CodeJSONValue {
        let sources = try! json(#"""
        [{"status":"ok","fingerprint":{"provider":"codex","resolvedHomePath":"/sample/a/sessions","physicalSourceId":"a"}},
         {"status":"ok","fingerprint":{"provider":"codex","resolvedHomePath":"/sample/b/sessions","physicalSourceId":"b"}},
         {"status":"ok","fingerprint":{"provider":"codex","resolvedHomePath":"/sample/mirror","physicalSourceId":"a"}},
         {"status":"ok","fingerprint":{"provider":"claude","resolvedHomePath":"/sample/c/projects"}},
         {"status":"missing","fingerprint":{"provider":"grok","resolvedHomePath":"/sample/d"}}]
        """#)
        let pricing = CodeJSONValue.object([
            "status": .string("fresh"),
            "source": .string("https://raw.githubusercontent.com/BerriAI/litellm/main/model_prices_and_context_window.json"),
            "fetchedAt": .string("2026-12-20T14:36:27.994Z"),
            "knownModels": .int(6671)
        ])
        return .object(["contractVersion": .int(6), "buckets": .array(buckets), "sources": sources, "pricing": pricing])
    }

    static func ledgerChecks() throws {
        let plan = T3UsagePlan(now: now, zone: zone, config: config, force: true)
        precondition(plan.daily.t3String("untilDay") == "2026-12-14")
        precondition(plan.today.count == 1 && plan.today[0].t3String("sinceTime") == "2026-12-13T16:00:00.000Z")
        precondition(plan.rolling.t3String("sinceTime") == "2026-12-13T02:22:00.000Z")
        precondition(plan.rolling.t3String("untilTime") == "2026-12-14T02:22:00.000Z")
        precondition(plan.rolling.t3String("sinceDay") == "2026-12-13")
        for request in [plan.daily, plan.rolling] + plan.today {
            precondition(request.t3String("timeZone") == zone.identifier && request.t3Bool("awaitRefresh") == true)
            precondition(request.field("modelFilter") == config.field("settings")?.field("usageModelFilter"))
        }
        let today = "2026-12-14"
        let a = bucket("codex", "/sample/a/sessions", "model-a", today, [10, 60, 5, 25, 9], 0.125, partial: true)
        let b = bucket("codex", "/sample/b/sessions", "model-a", today, [20, 10, 10, 10, 4], 0.5)
        let c = bucket("claude", "/sample/c/projects", "model-c", today, [4, 4, 0, 2, 0], nil)
        let yesterday = bucket("codex", "/sample/a/sessions", "yesterday", "2026-12-13", [2, 2, 0, 1, 0], 0.01)
        let old = bucket("codex", "/sample/a/sessions", "old", "2026-11-30", [32, 0, 0, 0, 0], 0)
        let mirror = bucket("codex", "/sample/mirror", "model-a", today, [10, 60, 5, 25, 9], 0.125)
        let missing = bucket("grok", "/sample/d", "unused", today, [500, 0, 0, 0, 0], 1)
        let daily = fixture([a, b, c, yesterday, old, mirror, missing])
        let hours = fixture([timed(a, "2026-12-13T16:00:00.000Z"), timed(b, "2026-12-14T01:00:00Z"),
                             timed(c, "2026-12-14T01:00:00Z"), timed(yesterday, "2026-12-13T15:00:00Z")])
        let rolling = fixture([timed(yesterday, "2026-12-13T02:22:00.000Z"), timed(a, "2026-12-13T15:22:00Z"),
                               timed(b, "2026-12-14T00:22:00Z"), timed(c, "2026-12-14T01:22:00Z"),
                               timed(mirror, "2026-12-13T15:22:00Z"), timed(c, "2026-12-14T02:22:00Z")])
        let ledger = T3UsageLedger(plan: plan, config: config, day: daily, today: [hours], rolling: rolling)
        let plain = ledger.merge(nil, accounts: [])
        let day = plain.usageSummary(for: .today)!
        let hour = plain.t3Summary(for: .hours)!
        precondition(day.tokenCount == 160 && day.requestCount == 4 && day.bucketTotals.count == 24)
        precondition(day.bucketTotals[0] == 100 && day.bucketTotals[9] == 60 && day.bucketTotals.reduce(0,+) == 160)
        precondition(day.models.compactMap(\.inputTokens).reduce(0,+) == 123)
        precondition(day.models.compactMap(\.outputTokens).reduce(0,+) == 37)
        precondition(day.models.compactMap(\.cacheReadTokens).reduce(0,+) == 74)
        precondition(day.models.compactMap(\.cacheWriteTokens).reduce(0,+) == 15)
        precondition(day.models.compactMap(\.reasoningTokens).reduce(0,+) == 13)
        precondition(day.estimatedCost == 0.625 && day.hasUnpricedModels && day.previousTokenCount == 5)
        precondition(ledger.pricing?.status == "fresh" && ledger.pricing?.knownModels == 6671)
        precondition(ledger.unpricedModels?.map(\.model) == ["model-a", "model-c"])
        precondition(ledger.unpricedModels?.first?.tokenCount == 100 && ledger.unpricedModels?.first?.requestCount == 1)
        precondition(hour.tokenCount == 165 && hour.bucketTotals.count == 24 && hour.bucketTotals.reduce(0,+) == 165)
        precondition(hour.bucketTotals[0] == 5 && hour.bucketTotals[13] == 100 && hour.bucketTotals[22] == 50 && hour.bucketTotals[23] == 10)
        precondition(abs(hour.estimatedCost! - 0.635) < 0.000001)
        precondition(plain.usageSummary(for: .week)?.tokenCount == 160)
        precondition(plain.usageSummary(for: .month)?.tokenCount == 165)
        precondition(plain.t3Summary(for: .week)?.tokenCount == 165 && plain.t3Summary(for: .month)?.tokenCount == 197)
        precondition(plain.t3Summary(for: .quarter)?.bucketTotals.count == 90)
        precondition(plain.t3Summary(for: .week, providerID: "codex@work%231", model: "model-a")?.tokenCount == 50)
        precondition(plain.t3Summary(for: .hours, providerID: "codex", model: "model-a")?.tokenCount == 100)
        precondition(plain.usageSummary(for: .today, providerID: "claude")?.estimatedCost == nil)
        precondition(plain.usageSummary(for: .today, providerID: "codex")!.hasUnpricedModels)
        precondition(plain.dailyActivity?.days.last?.tokenCount == 160)
        let before = try JSONEncoder().encode(ledger)
        precondition(!String(decoding: before, as: UTF8.self).contains("/sample/"))
        let restored = try JSONDecoder().decode(T3UsageLedger.self, from: before)
        precondition(restored.merge(nil, accounts: []).t3Summary(for: .hours)?.tokenCount == 165)
        try mergeChecks(ledger)
        print("固定样本日、小时差值均为 0 Token，费用 0.625 和 0.635 美元，实例与模型筛选通过。")
    }

    static func mergeChecks(_ ledger: T3UsageLedger) throws {
        func model(_ id: String, _ provider: String, _ tokens: Int, _ origin: String? = nil) -> ModelUsage {
            ModelUsage(id: id, name: "model-a", providerID: provider, source: provider,
                       tokenCount: tokens, estimatedCostUSD: 1, requestCount: 1, bucketTokens: [tokens],
                       previousTokenCount: tokens, usageOrigin: origin)
        }
        let local = [model("old", "codex", 12345), model("other", "codex", 3, "codex:other"),
                     model("b", "claude-code", 80), model("pi", "openai", 7, "pi:another"),
                     model("chat", "chat-direct", 9), model("g", "grok", 6),
                     model("relay", "relay", 45678, "codex:351a17aa62e7880db34a8766")]
        let reference = DailyActivity(startDate: "2026-12-14", endDate: "2026-12-14",
            days: [ActivityDay(date: "2026-12-14", models: local.map {
                DailyModel(id: $0.id, name: $0.name, providerID: $0.providerID, source: $0.source,
                           tokenCount: $0.tokenCount, requestCount: 1, estimatedCostUSD: 1, usageOrigin: $0.usageOrigin)
            })])
        let remote = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [], balances: [],
            usage: [UsageSummary(period: .today, models: local)], dailyActivity: reference, monthlyActivity: reference)
        let result = ledger.merge(remote, accounts: [])
        precondition(result.usageSummary(for: .today)?.tokenCount == 169)
        precondition(result.usageOutsideT3(for: .today)?.tokenCount == 9)
        precondition(result.t3Summary(for: .hours)?.tokenCount == 165)
        precondition(result.dailyActivity?.days.last?.tokenCount == 169)
        precondition(result.monthlyActivity?.days.last?.tokenCount == 169)
        precondition(ledger.merge(result, accounts: []).usageSummary(for: .today)?.tokenCount == 169)
    }

    static func dstChecks() throws {
        let ny = TimeZone(identifier: "America/New_York")!
        let fall = T3UsagePlan(now: try Date("2026-11-02T04:45:07Z", strategy: .iso8601), zone: ny, config: config, force: false)
        precondition(fall.today.count == 2 && fall.today[0].field("untilTime") == fall.today[1].field("sinceTime"))
        let a = bucket("codex", "/sample/a/sessions", "model-a", "2026-11-01", [2,0,0,0,0], 0)
        let b = bucket("codex", "/sample/a/sessions", "model-a", "2026-11-01", [1,0,0,0,0], 0)
        let hours = fixture([timed(b, "2026-11-01T05:00:00Z"), timed(b, "2026-11-01T06:00:00.000Z")])
        let ledger = T3UsageLedger(plan: fall, config: config, day: fixture([a]), today: [hours], rolling: nil)
        let summary = ledger.merge(nil, accounts: []).usageSummary(for: .today)!
        precondition(summary.bucketTotals.count == 25 && summary.bucketTotals[1] == 1 && summary.bucketTotals[2] == 1)
        precondition(summary.estimatedCost == 0 && !summary.hasUnpricedModels)
        let spring = T3UsagePlan(now: try Date("2026-03-09T03:20:00Z", strategy: .iso8601), zone: ny, config: config, force: false)
        let c = bucket("codex", "/sample/a/sessions", "model-a", "2026-03-08", [2,0,0,0,0], 0)
        let short = T3UsageLedger(plan: spring, config: config, day: fixture([c]),
                                  today: [fixture([timed(c, "2026-03-08T07:00:00Z")])], rolling: nil)
        precondition(short.periods.first?.bucketTotals.count == 23 && short.periods.first?.bucketTotals[2] == 2)
    }

    @MainActor static func accountChecks() {
        func account(_ id: String, _ amount: Double, _ age: Double, _ reset: Double) -> ProviderAccount {
            let window = QuotaWindow(id: "5h", title: "额度", remaining: amount, resetDescription: "",
                                    resetAt: now.addingTimeInterval(reset))
            return ProviderAccount(id: id, name: id, plan: "", symbol: "circle", windows: [window],
                                   observedAt: now.addingTimeInterval(-age))
        }
        let old = account("codex", 0.7, 110, 800)
        let zero = account("codex", 0, 1, 100)
        let second = account("codex@work%231", 0.3, 1, 100)
        let expired = account("codex", 0.2, 0, -1)
        let merge = T3UsageStore.mergedAccounts
        var t3Zero = zero, t3Second = second, gatewayZero = zero
        t3Zero.quotaSource = .t3
        t3Second.quotaSource = .t3
        gatewayZero.quotaSource = .gateway
        precondition(merge([old], [zero, second], now) == [t3Zero, t3Second])
        precondition(merge([zero], [old], now) == [gatewayZero])
        precondition(merge([zero], [expired], now) == [gatewayZero])
        let expiredAccount = merge([], [expired], now).first
        precondition(expiredAccount?.statusCode == "upstream_expired" && expiredAccount?.quotaSource == .t3)
        precondition(expiredAccount?.windows.isEmpty == true)
    }

    @MainActor static func refreshChecks() async throws {
        let backend = T3CodeBackend.shared
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appending(path: UUID().uuidString)
        let store = T3UsageStore(directory: root)
        var providers = config.t3Array("providers")
        providers[0] = try json(#"""
        {"instanceId":"codex","driver":"codex","usageLimits":{"windows":[{"id":"w","remaining":0.4}]}}
        """#)
        await backend.setup(.object(["providers": .array(providers)]))
        let normal = Task { await store.refresh(zone: zone) }
        try await Task.sleep(for: .milliseconds(3))
        async let first: Void = store.refresh(force: true, zone: zone)
        async let second: Void = store.refresh(force: true, zone: zone)
        _ = await (normal.value, first, second)
        let calls = await backend.requests
        let quota = await backend.quotaCalls
        precondition(calls.count == 4 && calls.filter { $0.t3Bool("awaitRefresh") == true }.count == 2 && quota == 1)
        precondition(store.merge(with: nil)?.accounts.count == 1 && !store.refreshFailed)
        let saved = store.merge(with: nil)!
        let aged = store.merge(with: nil, now: saved.generatedAt.addingTimeInterval(301))
        precondition(aged?.staleSources == ["t3"] && !store.refreshFailed)
        await backend.setup(config, fail: true)
        await store.refresh(force: true, zone: zone)
        let cached = store.merge(with: nil)
        precondition(store.refreshFailed && cached?.staleSources == ["t3"])
        precondition(cached?.accounts == saved.accounts && cached?.generatedAt == saved.generatedAt)
        await backend.setup(config)
        await store.refresh(force: true, zone: zone)
        precondition(!store.refreshFailed && store.merge(with: nil)?.accounts == [])
        T3Settings.environmentId = "test-host-b"
        precondition(store.merge(with: nil) == nil)
        await backend.setup(config, fail: true)
        await store.refresh(zone: zone)
        let feedback = DashboardStore(repository: PartialProbe(), usageRefreshFailed: { store.refreshFailed })
        precondition(store.merge(with: nil) == nil && feedback.refreshFailureMessage?.contains("T3") == true)
        await feedback.refresh()
        precondition(feedback.manualRefreshFailed && feedback.manualRefreshCount == 1)

        // T3 首次断线时，已获得的余额和直连数据仍能显示，且不覆盖其他来源的提示。
        let balance = BalanceAccount(id: "sample", name: "示例", symbol: "circle", value: "3", unit: "USD",
                                     caption: "", remainingAmount: 3, totalAmount: nil)
        let direct = ModelUsage(id: "direct", name: "示例", providerID: "chat-direct", source: "直连",
                                tokenCount: 13, estimatedCostUSD: nil, requestCount: 1, bucketTokens: [13])
        let local = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [], balances: [balance],
                                      usage: [UsageSummary(period: .today, models: [direct])],
                                      staleSources: ["balance:sample"])
        let partial = store.merge(with: local)
        precondition(partial?.staleSources == ["balance:sample", "t3"] && partial?.balances.first?.remainingAmount == 3)
        precondition(partial?.usageSummary(for: .today)?.tokenCount == 13)
        await backend.setup(.object(["providers": .array(providers)]), summary: .unavailable)
        await store.refresh(force: true, zone: zone)
        precondition(store.merge(with: nil)?.accounts.count == 1 && store.merge(with: nil)?.staleSources == ["t3"])
        precondition(store.merge(with: partial)?.staleSources == ["balance:sample", "t3"])
        T3Settings.environmentId = "test-host-c"
        precondition(feedback.refreshFailureMessage == nil && store.merge(with: nil) == nil)
        await backend.setup(config, fail: true)
        await store.refresh(zone: zone)
        precondition(store.refreshFailed && store.merge(with: nil) == nil)
        T3Settings.isConfigured = false
        await store.refresh(zone: zone)
        precondition(feedback.refreshFailureMessage == nil)
        T3Settings.isConfigured = true
        await backend.setup(config, summary: .empty)
        await store.refresh(force: true, zone: zone)
        let empty = store.merge(with: nil)
        precondition(empty?.usageSummary(for: .today)?.tokenCount == 0 && empty?.staleSources == nil)
        await feedback.refresh()
        precondition(feedback.refreshFailureMessage == nil && !feedback.manualRefreshFailed && feedback.manualRefreshCount == 2)
        T3Settings.environmentId = "test-host-d"
        await backend.setup(config, pending: true)
        await store.refresh(zone: zone)
        try await Task.sleep(for: .milliseconds(70))
        let follow = await backend.requests
        precondition(follow.count == 4 && follow.suffix(2).allSatisfy { $0.t3Bool("awaitRefresh") == true })
        precondition(store.merge(with: nil)?.usageSummary(for: .today)?.tokenCount == 2 && !store.refreshFailed)
        let dashboardProbe = PartialProbe()
        let dashboard = DashboardStore(repository: dashboardProbe)
        let warm = Task { await dashboard.load() }
        try await Task.sleep(for: .milliseconds(3))
        async let a: Void = dashboard.load(force: true)
        async let b: Void = dashboard.load(force: true)
        _ = await (a, b, warm.value)
        precondition(dashboard.snapshot?.refreshingSources == ["quota:slow"])
        try await Task.sleep(for: .milliseconds(80))
        let requested = await dashboardProbe.calls
        precondition(requested == [false, true] && dashboard.snapshot?.refreshingSources == nil)
        // 验证开启本地网关时仅过滤 T3 传入的 Codex，保留其他 Provider
        let window = QuotaWindow(id: "w", title: "Session", remaining: 0.5, resetDescription: "", kind: "fiveHour")
        let gwCodex = ProviderAccount(id: "codex", name: "Codex", plan: "Plus", symbol: "terminal", windows: [window], observedAt: now, quotaSource: .gateway)
        let t3Codex = ProviderAccount(id: "codex", name: "Codex", plan: "Plus", symbol: "terminal", windows: [QuotaWindow(id: "w", title: "Session", remaining: 0.1, resetDescription: "", kind: "fiveHour")], observedAt: now.addingTimeInterval(60), quotaSource: .t3)
        let t3CodexWork = ProviderAccount(id: "codex@work", name: "Codex · work", plan: "Plus", symbol: "terminal", windows: [window], observedAt: now, quotaSource: .t3)
        let t3Claude = ProviderAccount(id: "claude", name: "Claude", plan: "Pro", symbol: "sparkles", windows: [window], observedAt: now, quotaSource: .t3)
        let merged = T3UsageStore.mergeAccounts([gwCodex], [t3Codex, t3CodexWork, t3Claude], now: now, excludeIncomingCodex: true)
        precondition(merged.count == 2)
        precondition(merged.first(where: { $0.id == "codex" })?.windows.first?.remaining == 0.5)
        precondition(merged.first(where: { $0.id == "codex" })?.quotaSource == .gateway)
        precondition(merged.first(where: { $0.id == "claude" })?.quotaSource == .t3)
        print("零额度、首次失败、刷新反馈、缓存与部分结果、切换主机、零用量恢复、强刷合并及补拉通过。")
    }

    @MainActor static func main() async throws {
        try ledgerChecks()
        try dstChecks()
        accountChecks()
        try await refreshChecks()
    }
}

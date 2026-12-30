import Foundation

private enum SampleRefreshError: Error { case unavailable }

private actor RefreshProbe: SnapshotRepository {
    private(set) var calls = 0
    private var shouldFail = false
    func failNext() { shouldFail = true }

    func fetchSnapshot() async throws -> DashboardSnapshot {
        calls += 1
        if shouldFail {
            shouldFail = false
            throw SampleRefreshError.unavailable
        }
        return try await DemoSnapshotRepository().fetchSnapshot()
    }
}

@main
struct UsageFilteringChecks {
    @MainActor
    static func main() async throws {
        let snapshot = try await DemoSnapshotRepository().fetchSnapshot()
        let expectations: [(UsagePeriod, Int, Int, Int, Int)] = [
            (.today, 8_420_000, 5_300_000, 2_100_000, 1_020_000),
            (.week, 42_680_000, 26_840_000, 10_670_000, 5_170_000),
            (.month, 186_200_000, 116_380_000, 47_290_000, 22_530_000)
        ]
        for (period, all, codex, claude, buddy) in expectations {
            let total = snapshot.usageSummary(for: period)!
            precondition(total.tokenCount == all)
            precondition(total.bucketTotals.reduce(0, +) == all)
            for (id, count) in [("codex", codex), ("claude", claude), ("workbuddy", buddy)] {
                let filtered = snapshot.usageSummary(for: period, providerID: id)!
                precondition(filtered.tokenCount == count)
                precondition(filtered.models.allSatisfy { $0.providerID == id })
                precondition(filtered.bucketTotals.reduce(0, +) == count)
                precondition(filtered.requestCount == filtered.models.reduce(0) { $0 + $1.requestCount })
                precondition(abs(filtered.models.reduce(0.0) { $0 + filtered.share(for: $1) } - 1) < 0.000001)
            }
            precondition(snapshot.usageSummary(for: period, providerID: "unknown")!.models.isEmpty)
        }
        precondition(snapshot.usageSummary(for: .today, providerID: "codex")!.cost == "$8.35")
        precondition(snapshot.usageSummary(for: .today, providerID: "claude")!.cost == "$3.28")
        precondition(snapshot.usageSummary(for: .today, providerID: "workbuddy")!.cost == "价格待填写")
        precondition(snapshot.usageSummary(for: .today)!.cost == "$11.63")
        precondition(snapshot.usageSummary(for: .today)!.hasUnpricedModels)
        let historicalModels = [
            ModelUsage(id: "a", name: "active", providerID: "codex", source: "OpenAI", tokenCount: 100, estimatedCostUSD: 1, requestCount: 2, bucketTokens: [40, 60]),
            ModelUsage(id: "b", name: "old", providerID: "ciyuan", source: "Ciyuan", tokenCount: 30, estimatedCostUSD: 3, requestCount: 1, bucketTokens: [10, 20]),
            ModelUsage(id: "c", name: "old", providerID: "command-code", source: "CommandCode", tokenCount: 20, estimatedCostUSD: 2, requestCount: 1, bucketTokens: [20, 0]),
            ModelUsage(id: "d", name: "other", providerID: "workbuddy", source: "WorkBuddy", tokenCount: 50, estimatedCostUSD: 4, requestCount: 1, bucketTokens: [0, 50]),
            ModelUsage(id: "e", name: "unused", providerID: "empty", source: "Empty", tokenCount: 0, estimatedCostUSD: nil, requestCount: 0, bucketTokens: [0, 0])
        ]
        let historical = DashboardSnapshot(generatedAt: .now, isDemo: false, accounts: [], balances: [], usage: [
            UsageSummary(period: .today, models: historicalModels, previousTokenCount: 100,
                         previousByProvider: ["codex": 40, "ciyuan": 20, "command-code": 10, "workbuddy": 30])
        ])
        let visible = historical.usageSummary(for: .today)!
        precondition(visible.tokenCount == 150 && visible.requestCount == 3 && visible.bucketTotals == [40, 110])
        precondition(visible.cost == "$5.00" && visible.previousTokenCount == 70)
        precondition(historical.availableUsageProviders.map(\.id).sorted() == ["codex", "workbuddy"])
        precondition(historical.usageSummary(for: .today, providerID: "codex")!.tokenCount == 100)
        precondition(historical.usageSummary(for: .today, providerID: "workbuddy")!.tokenCount == 50)
        precondition(historical.usageSummary(for: .today, providerID: "ciyuan")!.models.isEmpty)
        precondition(!UsageSourcePolicy.isVisible("CommandCode") && !UsageSourcePolicy.isVisible("command-code"))
        let day = ActivityDay(date: "2026-10-28", models: [
            DailyModel(id: "a", name: "a", providerID: "codex", source: "OpenAI", tokenCount: 100, requestCount: 2, estimatedCostUSD: 1),
            DailyModel(id: "b", name: "b", providerID: "ciyuan", source: "Ciyuan", tokenCount: 30, requestCount: 1, estimatedCostUSD: 3),
            DailyModel(id: "c", name: "c", providerID: "command-code", source: "CommandCode", tokenCount: 20, requestCount: 1, estimatedCostUSD: 2),
            DailyModel(id: "d", name: "d", providerID: "workbuddy", source: "WorkBuddy", tokenCount: 50, requestCount: 1, estimatedCostUSD: 4)
        ])
        precondition(day.matching(nil).reduce(0) { $0 + $1.tokenCount } == 150)
        precondition(day.matching("codex").map(\.tokenCount) == [100])
        precondition(day.matching("workbuddy").map(\.tokenCount) == [50])
        precondition(day.matching("command-code").isEmpty)
        let monthly = DailyActivity(startDate: "2026-09-15", endDate: "2026-11-02", days: [day,
            ActivityDay(date: "2026-09-16", models: [day.models[0]]),
            ActivityDay(date: "2026-08-31", models: [day.models[0]])])
        let allMonths = monthly.months(providerID: nil)
        precondition(allMonths.map(\.id) == ["2026-11", "2026-10", "2026-09"])
        precondition(!allMonths[0].hasRecords && allMonths[1].tokenCount == 150 && allMonths[2].tokenCount == 100)
        precondition(!allMonths[0].isPartial && !allMonths[1].isPartial && allMonths[2].isPartial)
        precondition(monthly.months(providerID: "workbuddy")[1].tokenCount == 50)
        precondition(!monthly.months(providerID: "workbuddy")[2].hasRecords)
        precondition(allMonths[1].days.map(\.date) == ["2026-10-28"])
        precondition(monthly.months(providerID: "workbuddy")[1].days.flatMap(\.models).map(\.id) == ["d"])

        let reducedDay = ActivityDay(date: day.date, models: [
            DailyModel(id: "a", name: "a", providerID: "codex", source: "OpenAI", tokenCount: 40, requestCount: 1, estimatedCostUSD: 0.4),
        ])
        let refresh = DailyActivity(startDate: "2026-10-01", endDate: "2026-11-03", days: [reducedDay])
        let saved = refresh.retainingHistory(from: monthly)
        var cached = DashboardSnapshot(generatedAt: .now, isDemo: false, accounts: [], balances: [], usage: [],
                                       dailyActivity: refresh, monthlyActivity: saved)
        let bytes = try JSONEncoder().encode(cached.replacingBalances([]))
        cached = try JSONDecoder().decode(DashboardSnapshot.self, from: bytes)
        let restored = refresh.retainingHistory(from: cached.monthlyActivity)
        precondition(cached.dailyActivity?.days.first?.models.first?.tokenCount == 40)
        precondition(cached.availableUsageProviders.map(\.id).sorted() == ["codex", "workbuddy"])
        precondition(restored.months(providerID: nil).map(\.tokenCount) == [0, 150, 100])
        precondition(restored.months(providerID: "codex")[1].days.first?.models.first?.estimatedCostUSD == 1)
        let expandedDay = ActivityDay(date: day.date, models: [
            DailyModel(id: "a", name: "a", providerID: "codex", source: "OpenAI", tokenCount: 120, requestCount: 3, estimatedCostUSD: 1.2),
        ])
        let expanded = DailyActivity(startDate: refresh.startDate, endDate: refresh.endDate, days: [expandedDay])
            .retainingHistory(from: restored)
        precondition(expanded.months(providerID: nil).map(\.tokenCount) == [0, 170, 100])

        let richActivity = DailyActivity(
            startDate: "2026-09-15",
            endDate: "2026-12-01",
            days: [
                ActivityDay(date: "2026-09-20", models: [
                    DailyModel(id: "codex:gpt-6.1-sol", name: "gpt-6.1-sol", providerID: "codex", source: "OpenAI", tokenCount: 400, requestCount: 2, estimatedCostUSD: 2.0)
                ]),
                ActivityDay(date: "2026-10-10", models: [
                    DailyModel(id: "codex:gpt-6.1-sol", name: "gpt-6.1-sol", providerID: "codex", source: "OpenAI", tokenCount: 600, requestCount: 3, estimatedCostUSD: 3.0),
                    DailyModel(id: "claude:claude-sonnet", name: "claude-sonnet", providerID: "claude", source: "Claude", tokenCount: 300, requestCount: 1, estimatedCostUSD: 1.5)
                ]),
                ActivityDay(date: "2026-10-18", models: [
                    DailyModel(id: "codex:gpt-6.1-sol", name: "gpt-6.1-sol", providerID: "codex", source: "OpenAI", tokenCount: 400, requestCount: 2, estimatedCostUSD: nil),
                    DailyModel(id: "antigravity:gemini-4-neon", name: "gemini-4-neon", providerID: "antigravity", source: "Antigravity", tokenCount: 500, requestCount: 4, estimatedCostUSD: 3.5),
                    DailyModel(id: "workbuddy:kimi-k3", name: "kimi-k3", providerID: "workbuddy", source: "WorkBuddy", tokenCount: 200, requestCount: 2, estimatedCostUSD: nil)
                ]),
                ActivityDay(date: "2026-12-01", models: [
                    DailyModel(id: "codex:gpt-6.1-sol", name: "gpt-6.1-sol", providerID: "codex", source: "OpenAI", tokenCount: 100, requestCount: 1, estimatedCostUSD: 0.5)
                ])
            ]
        )
        let richMonths = richActivity.months(providerID: nil)
        precondition(richMonths.map(\.id) == ["2026-12", "2026-11", "2026-10", "2026-09"])
        let decMonth = richMonths[0]
        let novMonth = richMonths[1]
        let octMonth = richMonths[2]
        let sepMonth = richMonths[3]
        precondition(decMonth.displayTitle == "2026 年 12 月" && octMonth.displayTitle == "2026 年 10 月" && sepMonth.displayTitle == "2026 年 9 月")
        precondition(decMonth.dailySeries(in: richActivity).map(\.date) == ["2026-12-01"])
        precondition(decMonth.calendarDayCount(in: richActivity) == 1)
        precondition(decMonth.monthOverMonthChange(comparedTo: novMonth) == nil)

        precondition(octMonth.tokenCount == 2000 && octMonth.requestCount == 12 && octMonth.activeDayCount == 2)
        precondition(abs((octMonth.estimatedCostUSD ?? 0) - 8.0) < 0.000001 && octMonth.hasUnpricedModels)
        precondition(octMonth.averageTokensPerRequest == 166 && octMonth.averageTokensPerActiveDay == 1000)
        precondition(abs((octMonth.averageCostPerActiveDayUSD ?? 0) - 4.0) < 0.000001)
        precondition(octMonth.peakDay?.date == "2026-10-18" && octMonth.peakDay?.tokenCount == 1100 && octMonth.peakDay?.requestCount == 8)
        precondition(abs((octMonth.peakDay?.estimatedCostUSD ?? 0) - 3.5) < 0.000001)
        precondition(octMonth.dailySeries(in: richActivity).count == 31 && octMonth.calendarDayCount(in: richActivity) == 31)

        let octProviders = octMonth.providerBreakdown
        precondition(octProviders.map(\.id) == ["codex", "antigravity", "claude", "workbuddy"])
        precondition(abs(octProviders.reduce(0.0) { $0 + $1.tokenShare } - 1.0) < 0.000001)
        precondition(octProviders[0].modelCount == 1 && octProviders[0].hasUnpricedModels)
        precondition(abs((octProviders[0].estimatedCostUSD ?? 0) - 3.0) < 0.000001)
        precondition(abs((octProviders[0].costShare ?? 0) - 0.375) < 0.000001)
        precondition(abs((octProviders[1].costShare ?? 0) - 0.4375) < 0.000001)
        precondition(octProviders[3].estimatedCostUSD == nil && octProviders[3].costShare == nil)

        let octModels = octMonth.modelBreakdown
        precondition(octModels.first?.id == "codex:gpt-6.1-sol" && octModels.first?.activeDayCount == 2 && octModels.first?.hasUnpricedDays == true)
        precondition(octModels.first?.requestCount == 5 && abs((octModels.first?.estimatedCostUSD ?? 0) - 3.0) < 0.000001)
        precondition(abs((octModels.first?.share ?? 0) - 0.5) < 0.000001)
        precondition(octMonth.topProvider?.id == "codex" && octMonth.topModel?.id == "codex:gpt-6.1-sol" && octMonth.topCostModel?.id == "antigravity:gemini-4-neon")
        precondition(abs((octMonth.monthOverMonthChange(comparedTo: sepMonth) ?? 0) - 400.0) < 0.000001)

        let sepSeries = sepMonth.dailySeries(in: richActivity)
        precondition(sepMonth.isPartial && sepSeries.count == 16 && sepSeries.first?.date == "2026-09-15" && sepSeries.last?.date == "2026-09-30")

        precondition(UsageFormat.percentage(0) == "0%")
        precondition(UsageFormat.percentage(0.002) == "<1%")
        precondition(UsageFormat.percentage(0.625) == "62.5%")
        precondition(UsageFormat.percentage(0.5) == "50%")
        precondition(UsageFormat.percentage(1.0) == "100%")
        precondition(QuotaDisplay.percentage(remaining: 0.72, showUsed: false) == 72)
        precondition(QuotaDisplay.percentage(remaining: 0.72, showUsed: true) == 28)
        precondition(QuotaDisplay.percentage(remaining: 1, showUsed: true) == 0)
        precondition(QuotaDisplay.percentage(remaining: 0, showUsed: true) == 100)
        precondition(QuotaDisplay.fraction(remaining: .nan, showUsed: true) == nil)
        precondition(QuotaDisplay.fraction(remaining: -0.1, showUsed: false) == nil)
        precondition(QuotaLevel.forRemaining(0.51) == .normal)
        precondition(QuotaLevel.forRemaining(0.50) == .caution)
        precondition(QuotaLevel.forRemaining(0.25) == .warning)
        precondition(QuotaLevel.forRemaining(0) == .exhausted)
        precondition(QuotaLevel.forRemaining(-1) == nil)
        let grok = snapshot.accounts.first { $0.id == "grok" }!
        precondition(!snapshot.balances.contains { $0.id == "grok" })
        precondition(QuotaDisplay.percentage(remaining: grok.windows[0].remaining, showUsed: true) == 8)
        let vpnDemo = snapshot.balances.first { $0.id == "vpn-demo" }!
        precondition(vpnDemo.value == "128.6" && vpnDemo.caption == "剩余流量")
        precondition(QuotaDisplay.percentage(remaining: vpnDemo.remainingFraction!, showUsed: false) == 13)
        precondition(QuotaDisplay.percentage(remaining: vpnDemo.remainingFraction!, showUsed: true) == 87)
        let unknown = snapshot.balances.first { $0.id == "relay-demo" }!
        precondition(unknown.remainingFraction == nil && unknown.value == "36.80")

        // 验证同轨道 100% 隐藏低层级配额，且 Antigravity 双轨道互不干扰
        let antigravityAccount = ProviderAccount(
            id: "antigravity",
            name: "Antigravity",
            plan: "Pro",
            symbol: "sparkles",
            windows: [
                QuotaWindow(id: "gemini-5h", title: "5 小时额度", remaining: 0.52, resetDescription: "2 小时后重置"),
                QuotaWindow(id: "gemini-weekly", title: "本周额度", remaining: 0.51, resetDescription: "3 天后重置"),
                QuotaWindow(id: "3p-5h", title: "5 小时额度", remaining: 1.0, resetDescription: "5 小时后重置"),
                QuotaWindow(id: "3p-weekly", title: "本周额度", remaining: 0.0, resetDescription: "4 天后重置")
            ]
        )
        precondition(antigravityAccount.visibleWindows.map(\.id) == ["gemini-5h", "gemini-weekly", "3p-weekly"])

        let codexExhaustedWeekly = ProviderAccount(
            id: "codex",
            name: "Codex",
            plan: "Plus",
            symbol: "command",
            windows: [
                QuotaWindow(id: "five-hour", title: "5 小时额度", remaining: 0.80, resetDescription: "3 小时后重置"),
                QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.004, resetDescription: "2 天后重置")
            ]
        )
        precondition(codexExhaustedWeekly.visibleWindows.map(\.id) == ["weekly"])

        let codexNormalWeekly = ProviderAccount(
            id: "codex",
            name: "Codex",
            plan: "Plus",
            symbol: "command",
            windows: [
                QuotaWindow(id: "five-hour", title: "5 小时额度", remaining: 0.80, resetDescription: "3 小时后重置"),
                QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.50, resetDescription: "2 天后重置")
            ]
        )
        precondition(codexNormalWeekly.visibleWindows.map(\.id) == ["five-hour", "weekly"])

        // 验证后端下发驼峰 kind: "fiveHour" 且无固定关键词标题时，同轨周/月 100% 仍正确折叠
        let camelKindAccount = ProviderAccount(
            id: "custom-sub",
            name: "Custom Sub",
            plan: "Max",
            symbol: "sparkles",
            windows: [
                QuotaWindow(id: "short-custom", title: "短窗限额", remaining: 0.75, resetDescription: "4 小时后重置", kind: "fiveHour"),
                QuotaWindow(id: "long-custom", title: "长窗限额", remaining: 0.0, resetDescription: "3 天后重置", kind: "weekly")
            ]
        )
        precondition(camelKindAccount.visibleWindows.map(\.id) == ["long-custom"])

        // 验证任意未来新订阅（多轨道前缀）仅凭 title/kind 泛化规则即可正确跨轨隔离
        let futureMultiTrackAccount = ProviderAccount(
            id: "future-ai",
            name: "Future AI",
            plan: "Ultra",
            symbol: "sparkles",
            windows: [
                QuotaWindow(id: "a-5h", title: "Alpha · 5 小时额度", remaining: 0.90, resetDescription: "2 小时后重置", kind: "fiveHour"),
                QuotaWindow(id: "a-weekly", title: "Alpha · 本周额度", remaining: 0.0, resetDescription: "4 天后重置", kind: "weekly"),
                QuotaWindow(id: "b-5h", title: "Beta · 5 小时额度", remaining: 0.45, resetDescription: "1 小时后重置", kind: "fiveHour"),
                QuotaWindow(id: "b-monthly", title: "Beta · 本月额度", remaining: 0.60, resetDescription: "15 天后重置", kind: "monthly")
            ]
        )
        precondition(futureMultiTrackAccount.visibleWindows.map(\.id) == ["a-weekly", "b-5h", "b-monthly"])

        // 验证多目录拆分出的 @source-* 子源在按基础服务（如 antigravity）筛选时自动汇总，且不串入其他自定义实例
        let splitSourcesSummary = UsageSummary(
            period: .today,
            models: [
                ModelUsage(id: "t3:antigravity@source-aaa:gemini-4-neon", name: "gemini-4-neon", providerID: "antigravity@source-aaa", source: "Antigravity · T3 托管", tokenCount: 1200, estimatedCostUSD: 2.0, requestCount: 3, bucketTokens: [1200, 0]),
                ModelUsage(id: "t3:antigravity@source-bbb:gemini-4-helium", name: "gemini-4-helium", providerID: "antigravity@source-bbb", source: "Antigravity · CLI", tokenCount: 800, estimatedCostUSD: 1.0, requestCount: 2, bucketTokens: [0, 800]),
                ModelUsage(id: "t3:antigravity@work:gemini-4-neon", name: "gemini-4-neon", providerID: "antigravity@work", source: "Antigravity · Work", tokenCount: 500, estimatedCostUSD: 0.5, requestCount: 1, bucketTokens: [500, 0])
            ],
            previousTokenCount: 900,
            previousByProvider: [
                "antigravity@source-aaa": 400,
                "antigravity@source-bbb": 200,
                "antigravity@work": 300
            ]
        )
        let agAllSources = splitSourcesSummary.filtered(providerID: "antigravity")
        precondition(agAllSources.models.count == 2)
        precondition(agAllSources.tokenCount == 2000 && agAllSources.requestCount == 5)
        precondition(agAllSources.previousTokenCount == 600)
        precondition(agAllSources.bucketTotals == [1200, 800])
        let agSingleSource = splitSourcesSummary.filtered(providerID: "antigravity@source-aaa")
        precondition(agSingleSource.models.count == 1 && agSingleSource.tokenCount == 1200 && agSingleSource.previousTokenCount == 400)
        let agWorkInstance = splitSourcesSummary.filtered(providerID: "antigravity@work")
        precondition(agWorkInstance.models.count == 1 && agWorkInstance.tokenCount == 500 && agWorkInstance.previousTokenCount == 300)

        let splitDay = ActivityDay(date: "2026-12-30", models: [
            DailyModel(id: "t3:antigravity@source-aaa:gemini-4-neon", name: "gemini-4-neon", providerID: "antigravity@source-aaa", source: "Antigravity · T3 托管", tokenCount: 1200, requestCount: 3, estimatedCostUSD: 2.0),
            DailyModel(id: "t3:antigravity@source-bbb:gemini-4-helium", name: "gemini-4-helium", providerID: "antigravity@source-bbb", source: "Antigravity · CLI", tokenCount: 800, requestCount: 2, estimatedCostUSD: 1.0),
            DailyModel(id: "t3:antigravity@work:gemini-4-neon", name: "gemini-4-neon", providerID: "antigravity@work", source: "Antigravity · Work", tokenCount: 500, requestCount: 1, estimatedCostUSD: 0.5)
        ])
        precondition(splitDay.matching("antigravity").count == 2)
        precondition(splitDay.matching("antigravity@source-bbb").count == 1)
        precondition(splitDay.matching("antigravity@work").count == 1)

        let probe = RefreshProbe()
        let store = DashboardStore(repository: probe)
        await store.load()
        await store.load()
        let successfulCalls = await probe.calls
        precondition(successfulCalls == 2 && store.snapshot != nil)
        let lastSuccess = store.snapshot?.generatedAt
        await probe.failNext()
        await store.load()
        precondition(store.snapshot?.generatedAt == lastSuccess)
        precondition(store.errorMessage == "暂时无法刷新，请稍后重试。仍显示上次快照。")
        precondition(store.refreshFailureMessage == store.errorMessage)
        print("Provider 过滤、额度切换、进度、刷新及失败保留快照核对通过。")
    }
}

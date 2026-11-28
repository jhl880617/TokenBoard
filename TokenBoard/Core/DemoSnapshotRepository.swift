import Foundation

struct DemoSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        try Task.checkCancellation()
        return DashboardSnapshot(
            generatedAt: Date(timeIntervalSince1970: 1_793_059_200), isDemo: true,
            accounts: [
                ProviderAccount(id: "codex", name: "Codex", plan: "Plus", symbol: "command", windows: [
                    QuotaWindow(id: "five-hour", title: "5 小时额度", remaining: 0.72, resetDescription: "2 小时 18 分后重置"),
                    QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.46, resetDescription: "周五 16:00 重置")
                ]),
                ProviderAccount(id: "claude", name: "Claude", plan: "Pro", symbol: "sun.max", windows: [
                    QuotaWindow(id: "session", title: "当前会话", remaining: 0.86, resetDescription: "3 小时 42 分后重置"),
                    QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.64, resetDescription: "周日 09:00 重置")
                ]),
                ProviderAccount(id: "grok", name: "Grok", plan: "订阅", symbol: "bolt", windows: [
                    QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.92, resetDescription: "重置时间暂不可用")
                ])
            ],
            balances: [
                BalanceAccount(id: "workbuddy", name: "WorkBuddy", symbol: "sparkles", value: "2,840", unit: "积分", caption: "剩余积分 · 估算", remainingAmount: nil, totalAmount: nil),
                BalanceAccount(id: "vpn-demo", name: "机场订阅", symbol: "cloud", value: "128.6", unit: "GB", caption: "剩余流量", remainingAmount: 128.6, totalAmount: 1000, usedCaption: "已用流量"),
                BalanceAccount(id: "relay-demo", name: "中转余额", symbol: "circle.hexagongrid", value: "36.80", unit: "USD", caption: "账户余额", remainingAmount: nil, totalAmount: nil)
            ],
            usage: [
                summary(.today, counts: [3_960_000, 1_340_000, 1_420_000, 680_000, 1_020_000], costs: [6.34, 2.01, 1.42, 1.86, nil], requests: [72, 26, 22, 10, 18], buckets: 24),
                summary(.week, counts: [20_070_000, 6_770_000, 7_210_000, 3_460_000, 5_170_000], costs: [31.90, 10.15, 7.11, 12.24, nil], requests: [380, 143, 124, 57, 122], buckets: 7),
                summary(.month, counts: [87_820_000, 28_560_000, 31_450_000, 15_840_000, 22_530_000], costs: [143.08, 42.10, 30.00, 51.00, nil], requests: [1500, 640, 600, 286, 578], buckets: 27)
            ])
    }

    private func summary(_ period: UsagePeriod, counts: [Int], costs: [Double?], requests: [Int], buckets: Int) -> UsageSummary {
        let identities = [
            ("codex-astra", "GPT-6 Astra", "codex", "CO · OpenAI"),
            ("codex-sol", "GPT-6.1 Sol", "codex", "CO · OpenAI"),
            ("claude-sonnet", "Claude Sonnet", "claude", "Claude"),
            ("claude-opus", "Claude Opus", "claude", "Claude"),
            ("workbuddy-kimi", "Kimi K3.1 Pro", "workbuddy", "WorkBuddy · 积分估算")
        ]
        let models = identities.indices.map { index in
            let identity = identities[index]
            return ModelUsage(id: identity.0, name: identity.1, providerID: identity.2,
                              source: identity.3, tokenCount: counts[index], estimatedCostUSD: costs[index],
                              requestCount: requests[index], bucketTokens: distribute(counts[index], count: buckets, seed: index))
        }
        return UsageSummary(period: period, models: models)
    }

    // Distribute the sample tokens exactly so the trend and totals agree for every filter.
    private func distribute(_ total: Int, count: Int, seed: Int) -> [Int] {
        let weights = (0..<count).map { index in 2 + ((index * 7 + seed * 11 + index * seed) % 13) }
        let sum = weights.reduce(0, +)
        var values = weights.map { total * $0 / sum }
        values[values.count - 1] += total - values.reduce(0, +)
        return values
    }
}

#if DEBUG
/// 仅调试：一直处于载入中，用来截取首次载入的占位卡片。
struct PendingSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        try await Task.sleep(for: .seconds(3600))
        throw CancellationError()
    }
    func cachedSnapshot() async -> DashboardSnapshot? { nil }
    func cacheWarning() async -> String? { nil }
}

/// 仅调试：模拟真实非 Demo 状态（含 Antigravity 双轨道 100% 折叠与底部“更新于”时间戳），用于视觉自检。
struct LiveProofSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        let base = try await DemoSnapshotRepository().fetchSnapshot()
        let accounts = [
            ProviderAccount(
                id: "antigravity",
                name: "Antigravity",
                plan: "Pro",
                symbol: "sparkles",
                windows: [
                    QuotaWindow(id: "gemini-5h", title: "5 小时额度", remaining: 0.52, resetDescription: "2 小时 10 分后重置"),
                    QuotaWindow(id: "gemini-weekly", title: "本周额度", remaining: 0.51, resetDescription: "3 天后重置"),
                    QuotaWindow(id: "3p-5h", title: "5 小时额度", remaining: 1.0, resetDescription: "5 小时后重置"),
                    QuotaWindow(id: "3p-weekly", title: "本周额度", remaining: 0.0, resetDescription: "4 天后重置")
                ]
            )
        ] + base.accounts
        return DashboardSnapshot(
            generatedAt: .now,
            isDemo: false,
            accounts: accounts,
            balances: base.balances,
            usage: base.usage
        )
    }
}

/// 仅调试：多订阅压力测试快照（8 个订阅账号 + 4 个余额账号 + 6 家来源用量），用于验证多订阅布局与滚动不回归。
struct ManySubscriptionsProofRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        let base = try await DemoSnapshotRepository().fetchSnapshot()
        let accounts: [ProviderAccount] = [
            ProviderAccount(
                id: "antigravity",
                name: "Antigravity",
                plan: "Pro",
                symbol: "sparkles",
                windows: [
                    QuotaWindow(id: "gemini-5h", title: "5 小时额度", remaining: 0.52, resetDescription: "2 小时 10 分后重置", kind: "fiveHour"),
                    QuotaWindow(id: "gemini-weekly", title: "本周额度", remaining: 0.51, resetDescription: "3 天后重置", kind: "weekly"),
                    QuotaWindow(id: "3p-5h", title: "5 小时额度", remaining: 1.0, resetDescription: "5 小时后重置", kind: "fiveHour"),
                    QuotaWindow(id: "3p-weekly", title: "本周额度", remaining: 0.0, resetDescription: "4 天后重置", kind: "weekly")
                ]
            ),
            ProviderAccount(
                id: "kiro",
                name: "Kiro",
                plan: "Pro",
                symbol: "bolt",
                windows: [
                    QuotaWindow(id: "monthly", title: "本月额度", remaining: 0.35, resetDescription: "12 天后重置", kind: "monthly")
                ],
                creditRemaining: 175,
                creditTotal: 500
            ),
            ProviderAccount(
                id: "devin",
                name: "Devin",
                plan: "Team",
                symbol: "terminal",
                windows: [
                    QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.78, resetDescription: "5 天后重置", kind: "weekly")
                ]
            ),
            ProviderAccount(
                id: "cursor",
                name: "Cursor",
                plan: "Pro+",
                symbol: "cursorarrow",
                windows: [
                    QuotaWindow(id: "five-hour", title: "5 小时额度", remaining: 0.65, resetDescription: "3 小时后重置", kind: "fiveHour"),
                    QuotaWindow(id: "monthly", title: "本月额度", remaining: 0.42, resetDescription: "18 天后重置", kind: "monthly")
                ]
            ),
            ProviderAccount(
                id: "windsurf",
                name: "Windsurf",
                plan: "Pro",
                symbol: "wind",
                windows: [
                    QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.88, resetDescription: "6 天后重置", kind: "weekly")
                ]
            )
        ] + base.accounts

        let balances = base.balances + [
            BalanceAccount(
                id: "deepseek",
                name: "DeepSeek",
                symbol: "circle",
                value: "48.20",
                unit: "CNY",
                caption: "账户余额",
                remainingAmount: 48.20,
                totalAmount: nil
            )
        ]

        let extraModels: [ModelUsage] = [
            ModelUsage(id: "ag-gemini", name: "gemini-4-neon", providerID: "antigravity", source: "Antigravity", tokenCount: 1_850_000, estimatedCostUSD: 3.10, requestCount: 34, bucketTokens: [850_000, 1_000_000]),
            ModelUsage(id: "cursor-sonnet", name: "claude-sonnet-5.5", providerID: "cursor", source: "Cursor", tokenCount: 920_000, estimatedCostUSD: 1.84, requestCount: 19, bucketTokens: [420_000, 500_000]),
            ModelUsage(id: "windsurf-swe", name: "swe-2-flash", providerID: "windsurf", source: "Windsurf", tokenCount: 640_000, estimatedCostUSD: 0.64, requestCount: 12, bucketTokens: [300_000, 340_000])
        ]
        let mergedUsage = base.usage.map { summary in
            UsageSummary(
                period: summary.period,
                models: summary.models + extraModels,
                previousTokenCount: summary.previousTokenCount,
                previousByProvider: summary.previousByProvider
            )
        }

        return DashboardSnapshot(
            generatedAt: .now,
            isDemo: false,
            accounts: accounts,
            balances: balances,
            usage: mergedUsage
        )
    }
}
/// 仅调试：内容接近一屏（1 个订阅 + 1 个余额），用于验证底部「更新于」在不同内容高度下的落点。
struct ShortProofSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        let base = try await DemoSnapshotRepository().fetchSnapshot()
        return DashboardSnapshot(
            generatedAt: .now,
            isDemo: false,
            accounts: Array(base.accounts.prefix(1)),
            balances: Array(base.balances.prefix(1)),
            usage: base.usage
        )
    }
}
/// 仅调试：内容只有用量卡与空余额按钮，用于验证「更新于」紧跟最后一张卡片。
struct MinimalProofSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        let base = try await DemoSnapshotRepository().fetchSnapshot()
        return DashboardSnapshot(
            generatedAt: .now,
            isDemo: false,
            accounts: [],
            balances: [],
            usage: base.usage
        )
    }
}

/// 仅调试：内容明显不足一屏（1 个订阅 + 空余额），用于验证「更新于」是否紧贴最后一张卡片。
struct TinyProofSnapshotRepository: SnapshotRepository {
    func fetchSnapshot() async throws -> DashboardSnapshot {
        let base = try await DemoSnapshotRepository().fetchSnapshot()
        return DashboardSnapshot(
            generatedAt: .now,
            isDemo: false,
            accounts: Array(base.accounts.prefix(1)),
            balances: [],
            usage: base.usage
        )
    }
}
#endif

import SwiftUI

#if DEBUG
private struct ChartProofData {
    let activity: DailyActivity
    let summary: UsageSummary
    let asOf: Date

    @MainActor static func load() async -> ChartProofData? {
        guard let snapshot = try? await DemoSnapshotRepository().fetchSnapshot(),
              let summary = snapshot.usageSummary(for: .today) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        let end = calendar.startOfDay(for: .now)
        let lastWeek = calendar.dateInterval(of: .weekOfYear, for: end)!.start
        let start = calendar.date(byAdding: .weekOfYear, value: -25, to: lastWeek)!
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let days = (0..<182).compactMap { index -> ActivityDay? in
            guard let date = calendar.date(byAdding: .day, value: index, to: start), date <= end else { return nil }
            let count = index % 7 == 0 ? 0 : (index * 631_739 % 9_200_000) + 10_000
            let models = (0..<(date == calendar.date(byAdding: .day, value: -4, to: end) ? 6 : 1)).map { number in
                let names = ["gpt-6.1-terra", "deepseek-v4.1-flash", "gpt-6-astra", "gpt-6-luna", "kimi-k3.1-pro", "gpt-6.1-sol"]
                return DailyModel(id: "model-\(number)", name: names[number], providerID: "codex", source: "OpenAI",
                                  tokenCount: count / (number + 1), requestCount: 12, estimatedCostUSD: 1.23)
            }
            return ActivityDay(date: formatter.string(from: date), models: count == 0 ? [] : models)
        }
        let activity = DailyActivity(startDate: formatter.string(from: start), endDate: formatter.string(from: end), days: days)
        let proofSummary: UsageSummary
        if ProcessInfo.processInfo.arguments.contains("--chart-proof-axis") {
            let buckets = [Int](repeating: 0, count: 8) + [1_300_000, 0, 8_800_000, 0, 1_000_000, 14_000_000, 29_000_000, 36_000_000, 8_770_000] + [Int](repeating: 0, count: 7)
            let model = ModelUsage(id: "axis-proof", name: "示例", providerID: "codex", source: "OpenAI", tokenCount: buckets.reduce(0, +), estimatedCostUSD: 10, requestCount: 402, bucketTokens: buckets)
            proofSummary = UsageSummary(period: .today, models: [model])
        } else {
            proofSummary = summary
        }
        return ChartProofData(activity: activity, summary: proofSummary, asOf: snapshot.generatedAt)
    }
}

struct ChartProofHost: View {
    let showRange: Bool
    @State private var data: ChartProofData?
    var body: some View {
        ScrollView {
            if let data {
                VStack(alignment: .leading, spacing: 18) {
                    if !showRange { Text("用量").font(BoardType.chinesePageTitle) }
                    if showRange {
                        UsageSummaryCard(summary: data.summary, hideAmounts: false, asOf: data.asOf)
                    } else if ProcessInfo.processInfo.arguments.contains("--chart-proof-monthly") {
                        MonthlyUsageView(activity: data.activity, providerID: nil, hideAmounts: false)
                    } else {
                        DailyActivityView(activity: data.activity, providerID: nil, hideAmounts: false)
                    }
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 30)
            }
        }.boardBackground().task { data = await ChartProofData.load() }
    }
}

private struct UsageProofRepository: SnapshotRepository {
    let activity: DailyActivity
    func fetchSnapshot() async throws -> DashboardSnapshot {
        var snapshot = try await DemoSnapshotRepository().fetchSnapshot()
        snapshot.dailyActivity = activity
        return snapshot
    }
}

private struct PreloadedProofRepository: SnapshotRepository {
    let snapshot: DashboardSnapshot
    func fetchSnapshot() async throws -> DashboardSnapshot { snapshot }
    func cachedSnapshot() async -> DashboardSnapshot? { snapshot }
}

struct UsageProofHost: View {
    @State private var store: DashboardStore?
    var body: some View {
        Group {
            if let store { AppShell(store: store).task { await store.load() } }
            else { ProgressView() }
        }.task {
            if let path = ProcessInfo.processInfo.environment["TOKENBOARD_PROOF_SNAPSHOT"] {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let loaded = try? decoder.decode(DashboardSnapshot.self, from: Data(contentsOf: URL(fileURLWithPath: path))) {
                    store = DashboardStore(repository: PreloadedProofRepository(snapshot: loaded))
                }
            } else if let data = await ChartProofData.load() {
                store = DashboardStore(repository: UsageProofRepository(activity: data.activity))
            }
        }
    }
}

private struct RefreshProofRepository: SnapshotRepository {
    private func sample() async -> DashboardSnapshot? {
        guard let demo = try? await DemoSnapshotRepository().fetchSnapshot() else { return nil }
        return DashboardSnapshot(generatedAt: demo.generatedAt, isDemo: false, accounts: demo.accounts,
                                 balances: demo.balances, usage: demo.usage)
    }
    func cachedSnapshot() async -> DashboardSnapshot? { await sample() }
    func fetchSnapshot() async throws -> DashboardSnapshot {
        try await Task.sleep(for: .seconds(8))
        guard let snapshot = await sample() else { throw ConnectionError.badResponse }
        return snapshot
    }
}

struct RefreshProofHost: View {
    @State private var store = DashboardStore(repository: RefreshProofRepository())
    var body: some View { DashboardView(store: store).task { await store.load() } }
}

struct WidgetProofHost: View {
    let showUsed: Bool
    private let sampleDate = Date(timeIntervalSince1970: 1_793_059_200)

    private struct CardCase: Identifiable {
        let id: String
        let label: String
        let snapshot: DashboardSnapshot
        let serviceID: String?
    }

    private var cases: [CardCase] {
        let now = sampleDate
        let fullAntigravity = ProviderAccount(
            id: "antigravity", name: "Antigravity", plan: "Pro", symbol: "sparkles",
            windows: [
                QuotaWindow(id: "gemini-5h", title: "5 小时额度", remaining: 0.52, resetDescription: "2 小时 10 分后重置", kind: "fiveHour"),
                QuotaWindow(id: "gemini-weekly", title: "本周额度", remaining: 0.51, resetDescription: "3 天后重置", kind: "weekly"),
                QuotaWindow(id: "3p-5h", title: "5 小时额度", remaining: 0.84, resetDescription: "4 小时 15 分后重置", kind: "fiveHour"),
                QuotaWindow(id: "3p-weekly", title: "本周额度", remaining: 0.22, resetDescription: "4 天后重置", kind: "weekly")
            ],
            observedAt: now
        )
        let collapsedAntigravity = ProviderAccount(
            id: "antigravity", name: "Antigravity", plan: "Pro", symbol: "sparkles",
            windows: [
                QuotaWindow(id: "gemini-5h", title: "5 小时额度", remaining: 0.52, resetDescription: "2 小时 10 分后重置", kind: "fiveHour"),
                QuotaWindow(id: "gemini-weekly", title: "本周额度", remaining: 0.51, resetDescription: "3 天后重置", kind: "weekly"),
                QuotaWindow(id: "3p-5h", title: "5 小时额度", remaining: 1.0, resetDescription: "5 小时后重置", kind: "fiveHour"),
                QuotaWindow(id: "3p-weekly", title: "本周额度", remaining: 0.0, resetDescription: "4 天后重置", kind: "weekly")
            ],
            observedAt: now
        )
        let codex = ProviderAccount(
            id: "codex", name: "Codex", plan: "Plus", symbol: "command",
            windows: [
                QuotaWindow(id: "five-hour", title: "5 小时额度", remaining: 0.72, resetDescription: "2 小时 18 分后重置", kind: "fiveHour"),
                QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.46, resetDescription: "周五 16:00 重置", kind: "weekly")
            ],
            observedAt: now
        )
        let grok = ProviderAccount(
            id: "grok", name: "Grok", plan: "订阅", symbol: "bolt",
            windows: [
                QuotaWindow(id: "weekly", title: "本周额度", remaining: 0.92, resetDescription: "3 天后重置", kind: "weekly")
            ],
            observedAt: now
        )

        let grokIssue = ProviderAccount(
            id: "grok", name: "Grok", plan: "X Premium", symbol: "bolt",
            windows: [],
            observedAt: now,
            statusCode: "upstream_missing_data",
            statusMessage: "官方未下发额度"
        )
        let codexAuthIssue = ProviderAccount(
            id: "codex", name: "Codex", plan: "Plus", symbol: "command",
            windows: [],
            observedAt: now,
            statusCode: "upstream_auth",
            statusMessage: "官方凭证失效"
        )

        let fullSnap = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [fullAntigravity, codex, grok], balances: [], usage: [])
        let collapsedSnap = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [collapsedAntigravity], balances: [], usage: [])
        let upstreamIssueSnap = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [grokIssue, codexAuthIssue], balances: [], usage: [])
        // 模拟 Codex 订阅掉线、但 Grok 仍在快照里：绑定 Codex 的小组件必须保持 Codex 骨架，绝不被 Grok 顶替。
        let droppedCodexSnap = DashboardSnapshot(generatedAt: now, isDemo: false, accounts: [grok], balances: [], usage: [])

        return [
            CardCase(id: "grok-issue", label: "Grok · 官方未下发额度", snapshot: upstreamIssueSnap, serviceID: "quota:grok"),
            CardCase(id: "codex-auth", label: "Codex · 官方凭证失效", snapshot: upstreamIssueSnap, serviceID: "quota:codex"),
            CardCase(id: "codex-dropped", label: "Codex 掉线 · 中性骨架不顶替", snapshot: droppedCodexSnap, serviceID: "quota:codex"),
            CardCase(id: "ag-4", label: "Antigravity · 4 额度", snapshot: fullSnap, serviceID: "quota:antigravity"),
            CardCase(id: "ag-3", label: "Antigravity · 周耗尽折叠 3 额度", snapshot: collapsedSnap, serviceID: "quota:antigravity"),
            CardCase(id: "unconfigured", label: "未选服务 · 引导骨架", snapshot: fullSnap, serviceID: nil)
        ]
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("2×2 小组件预览").font(BoardFont.sans(18, weight: .semibold))
                    Spacer()
                    Text(showUsed ? "已用模式" : "剩余模式")
                        .font(BoardFont.sans(12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
                LazyVGrid(columns: [GridItem(.fixed(170), spacing: 14), GridItem(.fixed(170), spacing: 14)], spacing: 16) {
                    ForEach(cases) { item in
                        VStack(spacing: 6) {
                            TokenWidgetView(entry: TokenEntry(
                                date: sampleDate,
                                snapshot: item.snapshot,
                                serviceID: item.serviceID,
                                isOffline: false,
                                showUsed: showUsed,
                                hideAmounts: false,
                                appearance: "跟随系统"
                            ))
                            .frame(width: 170, height: 170)
                            .background(BoardTheme.card, in: RoundedRectangle(cornerRadius: 25, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 25, style: .continuous)
                                    .stroke(BoardTheme.line.opacity(0.6), lineWidth: 0.5)
                            )
                            Text(item.label)
                                .font(BoardFont.sans(11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                if let grokIssue = cases.first(where: { $0.id == "grok-issue" })?.snapshot.accounts.first {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("用量页卡片 · 官方未下发状态")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                        ProviderCard(account: grokIssue, showsChevron: true)
                    }
                    .padding(.top, 4)
                }
            }
            .padding(18)
        }
        .background(BoardTheme.background.ignoresSafeArea())
    }
}

struct WidgetProofSheet: View {
    let snapshot: DashboardSnapshot
    let showUsed: Bool
    var hideAmounts = false
    let ids = ["quota:antigravity", "quota:antigravity#gemini", "quota:grok", "quota:codex", "balance:workbuddy", "balance:vpn-demo"]
    var body: some View {
        LazyVGrid(columns: [GridItem(.fixed(170)), GridItem(.fixed(170))], spacing: 14) {
            ForEach(ids, id: \.self) { id in
                TokenWidgetView(entry: TokenEntry(date: .now, snapshot: snapshot, serviceID: id,
                    isOffline: false, showUsed: showUsed, hideAmounts: hideAmounts, appearance: "跟随系统"))
                    .frame(width: 170, height: 170)
                    .background(BoardTheme.card, in: RoundedRectangle(cornerRadius: 25))
            }
        }.padding(18).background(BoardTheme.background)
    }
}
#endif

private struct DashboardPreview: View {
    @State private var store = DashboardStore(repository: DemoSnapshotRepository())
    init() { BoardFont.register() }
    var body: some View {
        AppShell(store: store).task { await store.load() }
    }
}

#Preview("概览 · 浅色") {
    DashboardPreview().preferredColorScheme(.light)
}

#Preview("概览 · 深色") {
    DashboardPreview().preferredColorScheme(.dark)
}

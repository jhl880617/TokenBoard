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

struct WidgetProofSheet: View {
    let snapshot: DashboardSnapshot
    let showUsed: Bool
    var hideAmounts = false
    let ids = ["quota:grok", "quota:codex", "balance:workbuddy", "balance:deepseek", "balance:vpn-demo"]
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

import SwiftUI

struct DailyActivityView: View {
    let activity: DailyActivity
    let providerID: String?
    let hideAmounts: Bool
    @State private var selectedDate: String?

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        cal.locale = Locale(identifier: "zh_CN")
        cal.firstWeekday = 2
        cal.minimumDaysInFirstWeek = 4
        return cal
    }
    private func date(_ value: String) -> Date? {
        let parts = value.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
    private func key(_ date: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    private var dates: [Date] {
        guard let end = date(activity.endDate) else { return [] }
        return (-181...0).compactMap { calendar.date(byAdding: .day, value: $0, to: end) }
    }
    private var counts: [String: Int] {
        Dictionary(activity.days.map { day in
            (day.date, day.matching(providerID).reduce(0) { $0 + $1.tokenCount })
        }, uniquingKeysWith: +)
    }
    private func peakDay(_ counts: [String: Int]) -> String {
        guard let peak = counts.filter({ $0.value > 0 }).max(by: { $0.value < $1.value }) else { return "—" }
        return "\(peak.key.suffix(5)) · \(UsageFormat.tokens(peak.value))"
    }
    private var currentDate: String { selectedDate ?? activity.endDate }
    private var models: [DailyModel] {
        activity.days.first(where: { $0.date == currentDate })?.matching(providerID) ?? []
    }
    private func streak(_ counts: [String: Int]) -> Int {
        guard let last = date(activity.endDate) else { return 0 }
        var current = last
        if (counts[key(current)] ?? 0) == 0,
           let previous = calendar.date(byAdding: .day, value: -1, to: current) { current = previous }
        var length = 0
        while key(current) >= activity.startDate, (counts[key(current)] ?? 0) > 0 {
            length += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: current) else { break }
            current = previous
        }
        return length
    }

    var body: some View {
        let dates = dates
        let counts = counts
        let active = counts.values.filter { $0 > 0 }
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("每日活动")
                    .font(BoardFont.sans(15.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer()
                Text(hideAmounts ? "••• 个有记录的日期" : "\(active.count) 个有记录的日期")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            if dates.count == 182 {
                ActivityHeatmap(
                    Dictionary(uniqueKeysWithValues: dates.map { day in
                        let count = counts[key(day)] ?? 0
                        return (day, hideAmounts && count > 0 ? 1 : count)
                    }),
                    weeks: 26, endDate: date(activity.endDate), calendar: calendar,
                    showsSummary: false,
                    selection: Binding(get: { selectedDate.flatMap(date) }, set: { selectedDate = $0.map(key) }),
                    messages: .init(title: "每日活动", noActivity: "暂无记录", today: "今天", less: "少", more: "多", previousWeek: "上一周", nextWeek: "下一周", dayAxis: "日期"),
                    style: .init(accent: BoardTheme.accent, ground: BoardTheme.card,
                                 empty: ClaudePalette.composerPlusFill, text: ClaudePalette.ink, secondary: ClaudePalette.secondaryInk,
                                 cornerRadius: 2, spacing: 3, minimumCellSize: 6, maximumCellSize: 14),
                    valueLabel: { hideAmounts ? "••••" : UsageFormat.tokens(Int($0)) + " Token" }
                ).environment(\.locale, Locale(identifier: "zh_CN"))
            }
            ClaudeDivider()
            Text(currentDate == key(Date()) ? "今天  \(currentDate)" : currentDate)
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
            if models.isEmpty {
                Text("该日期暂无记录")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            } else {
                let total = models.reduce(0) { $0 + $1.tokenCount }
                let requests = models.reduce(0) { $0 + $1.requestCount }
                let known = models.compactMap(\.estimatedCostUSD)
                HStack(alignment: .firstTextBaseline) {
                    Text(hideAmounts ? "••••" : UsageFormat.tokens(total))
                        .font(BoardTheme.number(28))
                        .foregroundStyle(ClaudePalette.ink)
                    Text("Token")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                }
                HStack {
                    HStack(spacing: 4) {
                        Text("估算费用")
                        CurrencyCostText(amount: known.count == models.count ? known.reduce(0, +) : nil, hideAmounts: hideAmounts)
                    }
                    Spacer()
                    Text("请求  " + (hideAmounts ? "•••" : "\(requests)"))
                }.font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
                ForEach(models) { model in
                    HStack(spacing: 9) {
                        ModelIcon(name: model.name, providerID: model.providerID, size: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.name)
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Text(model.source)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer(minLength: 4)
                        Text(hideAmounts ? "••••" : UsageFormat.tokens(model.tokenCount))
                            .foregroundStyle(ClaudePalette.ink)
                            .monospacedDigit()
                    }.font(BoardFont.sans(13))
                }
            }
            ClaudeDivider()
            HStack {
                stat("连续有记录", hideAmounts ? "•••" : "\(streak(counts)) 天")
                Spacer()
                stat("活跃日日均", hideAmounts ? "••••" : active.isEmpty ? "—" : UsageFormat.tokens(active.reduce(0, +) / active.count))
                Spacer()
                stat("峰值日", hideAmounts ? "••••" : peakDay(counts))
            }
        }.claudeCard(padded: true)
    }

    private func stat(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
            Text(value)
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
    }
}

struct MonthlyUsageEntry: View {
    let activity: DailyActivity
    let providerID: String?
    let hideAmounts: Bool

    var body: some View {
        let month = activity.months(providerID: providerID).first
        HStack {
            VStack(alignment: .leading, spacing: 6) {
                Text("月度用量")
                    .font(BoardFont.sans(15.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("查看各月每天的模型用量")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer()
            Text(hideAmounts ? "••••" : month?.hasRecords == true ? UsageFormat.tokens(month!.tokenCount) : "暂无记录")
                .font(BoardFont.sans(15, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(ClaudePalette.ink)
            ClaudeGlyph.chevron.sized(13).foregroundStyle(ClaudePalette.placeholderInk)
        }.claudeCard(padded: true).accessibilityIdentifier("usage.monthly.open")
    }
}

struct MonthlyUsagePage: View {
    let store: DashboardStore
    let activity: DailyActivity
    let providerID: String?
    let hideAmounts: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                MonthlyUsageView(activity: store.snapshot?.monthlyActivity ?? store.snapshot?.dailyActivity ?? activity,
                                 providerID: providerID, hideAmounts: hideAmounts)
                UsageUpdatedFooter(store: store)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 36)
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: "月度用量", leading: .back { dismiss() })
        }
        .contentMargins(.bottom, 24, for: .scrollContent)
        .contentMargins(.bottom, 24, for: .scrollIndicators)
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
    }
}

struct MonthlyUsageView: View {
    let activity: DailyActivity
    let providerID: String?
    let hideAmounts: Bool

    var body: some View {
        let months = activity.months(providerID: providerID)
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("月度用量")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text("Token")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(months) { month in
                if month.hasRecords {
                    DisclosureGroup {
                        ForEach(month.days) { day in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(day.date)
                                    .font(BoardFont.sans(12, weight: .medium))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(day.models) { model in
                                    modelRow(model)
                                }
                            }
                            .padding(.top, 12)
                        }
                    } label: {
                        monthLabel(month)
                    }
                    .tint(ClaudePalette.secondaryInk)
                } else {
                    monthLabel(month)
                }
                if month.id != months.last?.id {
                    ClaudeDivider()
                }
            }
        }.claudeCard(padded: true)
    }

    private func monthLabel(_ month: DailyActivity.Month) -> some View {
        HStack {
            Text(month.id.replacingOccurrences(of: "-", with: " 年 ") + " 月")
                .foregroundStyle(ClaudePalette.ink)
            if month.isPartial {
                Text("部分日期").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer()
            Text(hideAmounts ? "••••" : month.hasRecords ? UsageFormat.tokens(month.tokenCount) : "暂无记录")
                .monospacedDigit()
                .foregroundStyle(month.hasRecords || hideAmounts ? ClaudePalette.ink : ClaudePalette.secondaryInk)
        }.font(BoardFont.sans(14))
    }

    private func modelRow(_ model: DailyModel) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.name).font(BoardFont.sans(13)).foregroundStyle(ClaudePalette.ink)
                Text(model.source + " · " + (hideAmounts ? "••• 次请求" : "\(model.requestCount) 次请求"))
                    .font(BoardFont.sans(11)).foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 3) {
                Text(hideAmounts ? "••••" : UsageFormat.tokens(model.tokenCount))
                    .font(BoardFont.sans(13)).foregroundStyle(ClaudePalette.ink)
                if let cost = model.estimatedCostUSD {
                    CurrencyCostText(amount: cost, hideAmounts: hideAmounts)
                        .font(BoardFont.sans(11)).foregroundStyle(ClaudePalette.secondaryInk)
                }
            }.monospacedDigit()
        }.accessibilityElement(children: .combine)
    }
}

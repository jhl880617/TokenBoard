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

    @Environment(\.boardCardBackground) private var cardBackground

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
                    style: .init(accent: BoardTheme.accent, ground: cardBackground,
                                 empty: ClaudePalette.usageChartTrack, text: ClaudePalette.ink, secondary: ClaudePalette.secondaryInk,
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
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("月度用量")
                    .font(BoardFont.sans(15.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("查看各月统计、来源占比与明细")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer()
            if let month, month.hasRecords {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(hideAmounts ? "••••" : UsageFormat.tokens(month.tokenCount))
                        .font(BoardFont.sans(15, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.ink)
                    if month.estimatedCostUSD != nil {
                        CurrencyCostText(amount: month.estimatedCostUSD, hideAmounts: hideAmounts)
                            .font(BoardFont.sans(11.5))
                            .monospacedDigit()
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
            } else {
                Text(hideAmounts ? "••••" : "暂无记录")
                    .font(BoardFont.sans(15, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ClaudeGlyph.chevron.sized(13).foregroundStyle(ClaudePalette.placeholderInk)
        }.claudeCard(padded: true).accessibilityIdentifier("usage.monthly.open")
    }
}

struct MonthlyUsagePage: View {
    let store: DashboardStore
    let activity: DailyActivity
    let hideAmounts: Bool
    @State private var selectedProviderID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight

    init(store: DashboardStore, activity: DailyActivity, providerID: String?, hideAmounts: Bool) {
        self.store = store
        self.activity = activity
        self.hideAmounts = hideAmounts
        _selectedProviderID = State(initialValue: providerID)
    }

    private var availableProviders: [(id: String, name: String)] {
        store.snapshot?.availableUsageProviders ?? []
    }

    private var activeSelection: String? {
        selectedProviderID.flatMap { id in availableProviders.contains(where: { $0.id == id }) ? id : nil }
    }

    private var scopeName: String? {
        activeSelection.flatMap { id in availableProviders.first(where: { $0.id == id })?.name }
    }

    private var displayedActivity: DailyActivity {
        store.snapshot?.monthlyActivity ?? store.snapshot?.dailyActivity ?? activity
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                MonthlyUsageView(
                    activity: displayedActivity,
                    providerID: activeSelection,
                    hideAmounts: hideAmounts,
                    scopeName: scopeName
                )
                UsageUpdatedFooter(store: store)
            }
            .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 36)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if bottomBarHeight > 0 {
                Color.clear.frame(height: bottomBarHeight)
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(
                title: scopeName.map { "月度用量 · \($0)" } ?? "月度用量",
                leading: .back { dismiss() },
                showsBlurBackdrop: true
            ) {
                if !availableProviders.isEmpty {
                    ClaudeCircleMenuButton(accessibilityLabel: "筛选来源，当前\(scopeName ?? "全部来源")") {
                        Button {
                            selectedProviderID = nil
                        } label: {
                            if activeSelection == nil { Label("全部来源", image: "ClaudeIconCheck") }
                            else { Text("全部来源") }
                        }
                        ForEach(availableProviders, id: \.id) { provider in
                            Button {
                                selectedProviderID = provider.id
                            } label: {
                                if activeSelection == provider.id { Label(provider.name, image: "ClaudeIconCheck") }
                                else { Text(provider.name) }
                            }
                        }
                    } label: {
                        ClaudeGlyph.filter.sized(17)
                            .foregroundStyle(activeSelection == nil ? ClaudePalette.iconInk : BoardTheme.accent)
                    }
                }
            }
        }
        .contentMargins(.bottom, 24, for: .scrollContent)
        .contentMargins(.bottom, 24, for: .scrollIndicators)
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: availableProviders.map(\.id)) { _, ids in
            if let selectedProviderID, !ids.contains(selectedProviderID) {
                self.selectedProviderID = nil
            }
        }
        .refreshable { await store.refresh() }
    }
}

struct MonthlyUsageView: View {
    let activity: DailyActivity
    let providerID: String?
    let hideAmounts: Bool
    var scopeName: String? = nil

    private struct SelectedMonth: Identifiable {
        let id: String
    }

    @State private var selectedMonth: SelectedMonth?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let months = activity.months(providerID: providerID)
        let maxMonthTokens = max(1, months.map(\.tokenCount).max() ?? 0)

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(scopeName.map { "\($0) · 月度用量" } ?? "月度用量")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text("Token / 费用")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }

            if months.isEmpty {
                Text("暂无月度记录")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.vertical, 8)
            } else {
                ForEach(months) { month in
                    if month.hasRecords {
                        Button {
                            ClaudeHaptics.impact()
                            selectedMonth = SelectedMonth(id: month.id)
                        } label: {
                            monthRow(month, maxTokens: maxMonthTokens)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(PressFeedback())
                        .accessibilityIdentifier("usage.month.\(month.id)")
                    } else {
                        monthRow(month, maxTokens: maxMonthTokens)
                    }

                    if month.id != months.last?.id {
                        ClaudeDivider()
                    }
                }
            }
        }
        .claudeCard(padded: true)
        .sheet(item: $selectedMonth) { target in
            MonthlyDetailSheet(
                activity: activity,
                months: months,
                initialMonthID: target.id,
                scopeName: scopeName,
                hideAmounts: hideAmounts
            )
            .environment(\.colorScheme, colorScheme)
            .presentationDetents([.large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.groupedBackground)
        }
    }

    private func monthRow(_ month: DailyActivity.Month, maxTokens: Int) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(month.displayTitle)
                            .font(BoardFont.sans(15, weight: month.hasRecords ? .medium : .regular))
                            .foregroundStyle(month.hasRecords ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        if month.isPartial {
                            Text("部分日期")
                                .font(BoardFont.sans(11, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(ClaudePalette.warmSand, in: Capsule())
                        }
                    }

                    if month.hasRecords {
                        Text(hideAmounts ? "\(month.activeDayCount) 天活跃 · ••• 次请求" : "\(month.activeDayCount) 天活跃 · \(month.requestCount.formatted(.number.grouping(.automatic))) 次请求")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    } else {
                        Text("暂无记录")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.tertiaryInk)
                    }
                }

                Spacer(minLength: 8)

                if month.hasRecords {
                    HStack(spacing: 8) {
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(hideAmounts ? "••••" : UsageFormat.tokens(month.tokenCount))
                                .font(BoardFont.sans(15, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(ClaudePalette.ink)
                            if month.estimatedCostUSD != nil {
                                CurrencyCostText(amount: month.estimatedCostUSD, hideAmounts: hideAmounts)
                                    .font(BoardFont.sans(12))
                                    .monospacedDigit()
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            } else {
                                Text(hideAmounts ? "••••" : "价格待填写")
                                    .font(BoardFont.sans(11.5))
                                    .foregroundStyle(ClaudePalette.tertiaryInk)
                            }
                        }
                        ClaudeGlyph.chevron.sized(11)
                            .foregroundStyle(ClaudePalette.placeholderInk)
                    }
                } else {
                    Text(hideAmounts ? "••••" : "—")
                        .font(BoardFont.sans(14))
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
            }

            if month.hasRecords && !hideAmounts {
                let providers = month.providerBreakdown
                let colors = MonthlyProviderPalette.colorMap(for: providers)
                let segments = providers.map { (Double($0.tokenCount), colors[$0.id] ?? ClaudePalette.tertiaryInk) }
                MonthlyStackedBar(
                    segments: segments,
                    fillFraction: Double(month.tokenCount) / Double(max(1, maxTokens)),
                    height: 5
                )
            }
        }
    }
}

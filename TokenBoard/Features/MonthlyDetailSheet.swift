import SwiftUI

enum MonthlyProviderPalette {
    private static let swatches: [Color] = [
        BoardTheme.accent,
        Color(red: 0.80, green: 0.58, blue: 0.28),
        Color(red: 0.34, green: 0.49, blue: 0.67),
        Color(red: 0.36, green: 0.55, blue: 0.45),
        ClaudePalette.adaptive(0x6E57C7, 0x947EE8),
        ClaudePalette.adaptive(0xAD4585, 0xCF6AA8)
    ]

    static func colorMap(for providers: [DailyActivity.Month.ProviderStat]) -> [String: Color] {
        var map: [String: Color] = [:]
        for (index, provider) in providers.enumerated() {
            map[provider.id] = index < swatches.count ? swatches[index] : ClaudePalette.tertiaryInk
        }
        return map
    }
}

struct MonthlyStackedBar: View {
    let segments: [(value: Double, color: Color)]
    var fillFraction: Double = 1.0
    var height: CGFloat = 7

    var body: some View {
        let visible = segments.filter { $0.value.isFinite && $0.value > 0 }
        let total = visible.reduce(0.0) { $0 + $1.value }
        let clampedFill = min(1, max(0, fillFraction.isFinite ? fillFraction : 0))

        Canvas { context, size in
            let fullRect = CGRect(origin: .zero, size: size)
            if clampedFill < 1 || visible.isEmpty || total <= 0 {
                context.fill(
                    Path(roundedRect: fullRect, cornerRadius: size.height / 2),
                    with: .color(ClaudePalette.progressTrack)
                )
            }
            guard !visible.isEmpty, total > 0, clampedFill > 0 else { return }

            let activeWidth = min(size.width, max(min(12, size.width), size.width * clampedFill))
            let gap: CGFloat = visible.count > 1 ? min(3, activeWidth * 0.08) : 0
            let usable = max(0, activeWidth - gap * CGFloat(visible.count - 1))
            let minSeg = min(5.0, usable / CGFloat(visible.count))
            let extra = max(0, usable - minSeg * CGFloat(visible.count))

            var x: CGFloat = 0
            for (index, segment) in visible.enumerated() {
                let ratio = CGFloat(segment.value / total)
                let width: CGFloat
                if index == visible.count - 1 {
                    width = max(0, activeWidth - x)
                } else {
                    width = min(minSeg + extra * ratio, max(0, activeWidth - x))
                }
                if width > 0 {
                    let rect = CGRect(x: x, y: 0, width: width, height: size.height)
                    context.fill(
                        Path(roundedRect: rect, cornerRadius: size.height / 2),
                        with: .color(segment.color)
                    )
                }
                x += width + gap
            }
        }
        .frame(height: height)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }
}

private enum MonthlyDetailTab: String, CaseIterable, Identifiable {
    case models = "模型汇总"
    case days = "每日明细"
    var id: String { rawValue }
}

private enum ProviderShareMetric: String, CaseIterable, Identifiable {
    case tokens = "按 Token"
    case cost = "按金额"
    var id: String { rawValue }
}

struct MonthlyDetailSheet: View {
    let activity: DailyActivity
    let months: [DailyActivity.Month]
    let initialMonthID: String
    let scopeName: String?
    let hideAmounts: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var currentMonthID: String
    @State private var detailTab: MonthlyDetailTab = .models

    init(
        activity: DailyActivity,
        months: [DailyActivity.Month],
        initialMonthID: String,
        scopeName: String?,
        hideAmounts: Bool
    ) {
        self.activity = activity
        self.months = months
        self.initialMonthID = initialMonthID
        self.scopeName = scopeName
        self.hideAmounts = hideAmounts
        _currentMonthID = State(initialValue: initialMonthID)
    }

    private var currentIndex: Int? {
        months.firstIndex { $0.id == currentMonthID } ?? months.firstIndex { $0.hasRecords }
    }

    private var currentMonth: DailyActivity.Month? {
        currentIndex.map { months[$0] }
    }

    private var olderMonth: DailyActivity.Month? {
        guard let index = currentIndex, index + 1 < months.count else { return nil }
        return months[(index + 1)...].first(where: \.hasRecords)
    }

    private var newerMonth: DailyActivity.Month? {
        guard let index = currentIndex, index > 0 else { return nil }
        return months[..<index].last(where: \.hasRecords)
    }

    private var previousMonth: DailyActivity.Month? {
        guard let index = currentIndex, index + 1 < months.count else { return nil }
        return months[index + 1]
    }

    private var recordedMonthCount: Int {
        months.filter(\.hasRecords).count
    }

    var body: some View {
        NavigationStack {
            Group {
                if let month = currentMonth {
                    let providers = month.providerBreakdown
                    let colorMap = MonthlyProviderPalette.colorMap(for: providers)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            MonthlySummaryCard(
                                month: month,
                                activity: activity,
                                scopeName: scopeName,
                                hideAmounts: hideAmounts
                            )

                            if !providers.isEmpty {
                                ClaudeSectionHeader(title: "来源分布", leading: 4, top: 2, bottom: 0)
                                MonthlyProviderBreakdownCard(
                                    month: month,
                                    providers: providers,
                                    colorMap: colorMap,
                                    hideAmounts: hideAmounts
                                )
                            }

                            ClaudeSectionHeader(title: "使用分析", leading: 4, top: 2, bottom: 0)
                            MonthlyInsightsCard(
                                month: month,
                                previousMonth: previousMonth,
                                activity: activity,
                                hideAmounts: hideAmounts
                            )

                            ClaudeSegmentedPicker(
                                options: MonthlyDetailTab.allCases,
                                selection: $detailTab,
                                compact: false,
                                identifier: "monthly.detail.tab",
                                title: \.rawValue
                            )

                            if detailTab == .models {
                                MonthlyModelBreakdownCard(
                                    models: month.modelBreakdown,
                                    providerColors: colorMap,
                                    hideAmounts: hideAmounts
                                )
                            } else {
                                MonthlyDailyLogCard(
                                    days: month.days,
                                    hideAmounts: hideAmounts
                                )
                            }

                            CurrencyRateAttribution()
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 2)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 12)
                        .padding(.bottom, 32)
                    }
                    .navigationTitle(month.displayTitle)
                } else {
                    ClaudeEmptyStateView(
                        icon: .calendar,
                        title: "暂无月度记录",
                        message: "产生用量记录后，这里会按月汇总展示。",
                        style: .plain
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("月度明细")
                }
            }
            .background(ClaudePalette.groupedBackground.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .appSheetNavigationInset()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarCloseButton(accessibilityLabel: "关闭月度明细") {
                        dismiss()
                    }
                }

                if recordedMonthCount > 1 {
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        monthSwitchButton(
                            glyph: .back,
                            label: "上一个月",
                            target: olderMonth
                        )
                        monthSwitchButton(
                            glyph: .chevron,
                            label: "下一个月",
                            target: newerMonth
                        )
                    }
                }
            }
        }
    }

    private func monthSwitchButton(
        glyph: ClaudeGlyph,
        label: String,
        target: DailyActivity.Month?
    ) -> some View {
        Button {
            guard let target else { return }
            ClaudeHaptics.impact()
            withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                currentMonthID = target.id
            }
        } label: {
            glyph.sized(14)
                .foregroundStyle(ClaudePalette.iconInk)
                .opacity(target == nil ? 0.3 : 1)
        }
        .disabled(target == nil)
        .accessibilityLabel(label)
    }
}

private struct MonthlySummaryCard: View {
    let month: DailyActivity.Month
    let activity: DailyActivity
    let scopeName: String?
    let hideAmounts: Bool

    private var dateRangeText: String? {
        let series = month.dailySeries(in: activity)
        guard let first = series.first?.date, let last = series.last?.date else { return nil }
        let start = String(first.dropFirst(5)).replacingOccurrences(of: "-", with: "/")
        let end = String(last.dropFirst(5)).replacingOccurrences(of: "-", with: "/")
        return start == end ? start : "\(start) – \(end)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Text(scopeName.map { "\($0) · 当月总用量" } ?? "当月总用量")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer(minLength: 8)
                if month.isPartial {
                    Text("部分日期")
                        .font(BoardFont.sans(11, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(ClaudePalette.warmSand, in: Capsule())
                }
                if let dateRangeText {
                    Text(dateRangeText)
                        .font(BoardFont.sans(12))
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
            }

            Text(hideAmounts ? "••••" : UsageFormat.tokens(month.tokenCount))
                .font(BoardTheme.number(42))
                .tracking(0.3)
                .foregroundStyle(ClaudePalette.ink)
                .contentTransition(.numericText())
                .accessibilityIdentifier("monthly.detail.total")

            MonthlyRangeChart(month: month, activity: activity, hideAmounts: hideAmounts)
                .id(month.id)

            ClaudeDivider()

            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(month.hasUnpricedModels ? "估算总金额 · 部分待填写" : "估算总金额")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    CurrencyCostText(amount: month.estimatedCostUSD, hideAmounts: hideAmounts)
                        .font(BoardTheme.number(24))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("monthly.detail.cost")
                }
                Spacer(minLength: 16)
                VStack(alignment: .trailing, spacing: 4) {
                    Text("请求次数")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "•••" : month.requestCount.formatted(.number.grouping(.automatic)))
                        .font(BoardTheme.number(24))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("monthly.detail.requests")
                }
            }
        }
        .claudeCard(padded: true)
    }
}

private struct MonthlyRangeChart: View {
    let hideAmounts: Bool
    private let samples: [RangeLens.Sample]
    @State private var selectedRange: ClosedRange<Date>

    private static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    init(month: DailyActivity.Month, activity: DailyActivity, hideAmounts: Bool) {
        self.hideAmounts = hideAmounts
        let builtSamples = month.dailySeries(in: activity).map {
            RangeLens.Sample(date: $0.dayDate, value: Double($0.tokenCount))
        }
        self.samples = builtSamples
        if let first = builtSamples.first?.date, let last = builtSamples.last?.date {
            _selectedRange = State(initialValue: first...last)
        } else {
            _selectedRange = State(initialValue: Date.distantPast...Date.distantFuture)
        }
    }

    var body: some View {
        if hideAmounts {
            Text("用量图表已隐藏")
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(maxWidth: .infinity, minHeight: 140)
        } else {
            RangeLens(
                samples: samples,
                selection: $selectedRange,
                summary: .total,
                unit: "Token",
                minimumSpan: 1,
                showsAverage: false,
                messages: .init(
                    average: "区间平均",
                    total: "选中区间",
                    maximum: "区间最高",
                    minimum: "区间最低",
                    averageMark: "均值",
                    range: "选择区间",
                    chart: "当月每日用量",
                    dateAxis: "日期",
                    empty: "暂无用量",
                    widen: "扩大范围",
                    narrow: "缩小范围",
                    showAll: "显示全部",
                    showPrevious: "返回原范围",
                    hint: "左右滑动移动区间，拖动两端调整范围。"
                ),
                style: .init(
                    accent: BoardTheme.accent,
                    accentInk: .white,
                    text: BoardTheme.accent,
                    secondary: ClaudePalette.secondaryInk,
                    tertiary: ClaudePalette.placeholderInk,
                    dim: BoardTheme.accent.opacity(0.24),
                    grid: ClaudePalette.separator,
                    track: ClaudePalette.composerPlusFill.opacity(0.65),
                    chartHeight: 140,
                    numeralSize: 26
                ),
                valueLabel: { UsageFormat.tokens(Int($0)) }
            )
            .environment(\.calendar, Self.calendar)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .onChange(of: samples.map(\.date)) { _, dates in
                guard let first = dates.first, let last = dates.last else { return }
                selectedRange = first...last
            }
        }
    }
}

private struct MonthlyProviderBreakdownCard: View {
    let month: DailyActivity.Month
    let providers: [DailyActivity.Month.ProviderStat]
    let colorMap: [String: Color]
    let hideAmounts: Bool

    @State private var metric: ProviderShareMetric = .tokens

    private var canCompareCost: Bool {
        providers.count > 1
            && (month.estimatedCostUSD ?? 0) > 0
            && providers.contains { ($0.estimatedCostUSD ?? 0) > 0 }
    }

    private var activeMetric: ProviderShareMetric {
        canCompareCost ? metric : .tokens
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(activeMetric == .cost ? "金额占比" : "Token 占比")
                    .font(BoardFont.sans(13.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Spacer(minLength: 8)
                if canCompareCost && !hideAmounts {
                    ClaudeSegmentedPicker(
                        options: ProviderShareMetric.allCases,
                        selection: $metric,
                        compact: true,
                        identifier: "monthly.provider.metric",
                        title: \.rawValue
                    )
                }
            }

            let segments = providers.map { provider -> (value: Double, color: Color) in
                let value = activeMetric == .cost
                    ? max(0, provider.estimatedCostUSD ?? 0)
                    : Double(provider.tokenCount)
                return (value, colorMap[provider.id] ?? ClaudePalette.tertiaryInk)
            }
            MonthlyStackedBar(segments: segments, fillFraction: 1, height: 8)

            VStack(spacing: 12) {
                ForEach(Array(providers.enumerated()), id: \.element.id) { index, provider in
                    let dotColor = colorMap[provider.id] ?? ClaudePalette.tertiaryInk
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(dotColor)
                                .frame(width: 7, height: 7)
                            Text(provider.name)
                                .font(BoardFont.sans(14.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer(minLength: 8)
                            shareLabel(for: provider)
                                .font(BoardFont.sans(14.5, weight: .semibold))
                                .monospacedDigit()
                                .contentTransition(.numericText())
                        }
                        HStack(spacing: 6) {
                            Text("\(provider.modelCount) 个模型 · " + (hideAmounts ? "••• 次请求" : "\(provider.requestCount.formatted(.number.grouping(.automatic))) 次请求"))
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Spacer(minLength: 8)
                            HStack(spacing: 5) {
                                Text(hideAmounts ? "••••" : UsageFormat.tokens(provider.tokenCount))
                                Text("·")
                                    .foregroundStyle(ClaudePalette.tertiaryInk)
                                CurrencyCostText(amount: provider.estimatedCostUSD, hideAmounts: hideAmounts)
                            }
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .monospacedDigit()
                        }
                        .padding(.leading, 15)
                    }
                    if index + 1 < providers.count {
                        ClaudeDivider()
                    }
                }
            }
        }
        .claudeCard(padded: true)
        .onChange(of: canCompareCost) { _, allowed in
            if !allowed { metric = .tokens }
        }
    }

    @ViewBuilder
    private func shareLabel(for provider: DailyActivity.Month.ProviderStat) -> some View {
        if hideAmounts {
            Text("••%")
                .foregroundStyle(ClaudePalette.ink)
        } else if activeMetric == .cost {
            if let costShare = provider.costShare {
                Text(UsageFormat.percentage(costShare))
                    .foregroundStyle(ClaudePalette.ink)
            } else {
                Text("待填写")
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
        } else {
            Text(UsageFormat.percentage(provider.tokenShare))
                .foregroundStyle(ClaudePalette.ink)
        }
    }
}

private struct MonthlyInsightsCard: View {
    let month: DailyActivity.Month
    let previousMonth: DailyActivity.Month?
    let activity: DailyActivity
    let hideAmounts: Bool

    private var comparisonText: String {
        guard let change = month.monthOverMonthChange(comparedTo: previousMonth) else { return "暂无对比" }
        return String(format: "%+.1f%%", locale: Locale(identifier: "en_US_POSIX"), change)
    }

    private var peakText: String {
        guard let peak = month.peakDay else { return "—" }
        return "\(String(peak.date.suffix(5))) · \(UsageFormat.tokens(peak.tokenCount))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("平均每次请求")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "••••" : month.averageTokensPerRequest.map(UsageFormat.tokens) ?? "—")
                        .font(BoardTheme.number(25))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                }
                Spacer(minLength: 16)
                VStack(alignment: .trailing, spacing: 6) {
                    Text("活跃日日均")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "••••" : month.averageTokensPerActiveDay.map(UsageFormat.tokens) ?? "—")
                        .font(BoardTheme.number(25))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                }
            }

            if month.providerBreakdown.count > 1 || month.topModel != nil || month.topCostModel != nil {
                ClaudeDivider()
                if month.providerBreakdown.count > 1, let topProvider = month.topProvider {
                    metricRow("主力来源", value: hideAmounts ? "••%" : "\(topProvider.name) · \(UsageFormat.percentage(topProvider.tokenShare))")
                }
                if let topModel = month.topModel {
                    metricRow("Token 最多模型", value: hideAmounts ? "••%" : "\(topModel.name) · \(UsageFormat.percentage(topModel.share))")
                }
                if let topCost = month.topCostModel {
                    HStack(spacing: 12) {
                        Text("花费最高模型")
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        Spacer(minLength: 12)
                        HStack(spacing: 4) {
                            Text(topCost.name)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("·")
                                .foregroundStyle(ClaudePalette.tertiaryInk)
                            CurrencyCostText(amount: topCost.estimatedCostUSD, hideAmounts: hideAmounts)
                        }
                        .foregroundStyle(ClaudePalette.ink)
                        .monospacedDigit()
                    }
                    .font(BoardFont.sans(13))
                }
            }

            ClaudeDivider()

            metricRow("对比上月", value: hideAmounts ? "•••" : comparisonText)
            metricRow("单日峰值", value: hideAmounts ? "••••" : peakText)
            metricRow("活跃天数", value: hideAmounts ? "•••" : "\(month.activeDayCount) / \(month.calendarDayCount(in: activity)) 天")
            if let avgCost = month.averageCostPerActiveDayUSD {
                HStack(spacing: 12) {
                    Text("活跃日日均费用")
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer(minLength: 12)
                    CurrencyCostText(amount: avgCost, hideAmounts: hideAmounts)
                        .foregroundStyle(ClaudePalette.ink)
                        .monospacedDigit()
                }
                .font(BoardFont.sans(13))
            }
        }
        .claudeCard(padded: true)
    }

    private func metricRow(_ title: String, value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .foregroundStyle(ClaudePalette.secondaryInk)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(ClaudePalette.ink)
                .monospacedDigit()
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(BoardFont.sans(13))
    }
}

private struct MonthlyModelBreakdownCard: View {
    let models: [DailyActivity.Month.ModelStat]
    let providerColors: [String: Color]
    let hideAmounts: Bool

    var body: some View {
        VStack(spacing: 16) {
            ForEach(Array(models.enumerated()), id: \.element.id) { index, model in
                VStack(spacing: 9) {
                    HStack(spacing: 10) {
                        ModelIcon(name: model.name, providerID: model.providerID)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.name)
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("\(model.source) · " + (hideAmounts ? "••• 次请求" : "\(model.requestCount) 次请求 · \(model.activeDayCount) 天"))
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(hideAmounts ? "••••" : UsageFormat.tokens(model.tokenCount))
                                .font(BoardFont.sans(15, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(ClaudePalette.ink)
                            HStack(spacing: 4) {
                                Text(hideAmounts ? "••%" : UsageFormat.percentage(model.share))
                                if model.estimatedCostUSD != nil {
                                    Text("·")
                                        .foregroundStyle(ClaudePalette.tertiaryInk)
                                    CurrencyCostText(amount: model.estimatedCostUSD, hideAmounts: hideAmounts)
                                }
                            }
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .monospacedDigit()
                        }
                    }
                    ClaudeProgressBar(
                        fraction: model.share,
                        tint: (providerColors[model.providerID] ?? BoardTheme.accent).opacity(0.88),
                        height: 6
                    )
                }
                if index + 1 < models.count {
                    ClaudeDivider()
                }
            }
        }
        .claudeCard(padded: true)
    }
}

private struct MonthlyDailyLogCard: View {
    let days: [ActivityDay]
    let hideAmounts: Bool

    private static let inputFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let outputFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M 月 d 日 · EEE"
        return formatter
    }()

    private func dayTitle(_ dateString: String) -> String {
        guard let date = Self.inputFormatter.date(from: dateString) else { return dateString }
        return Self.outputFormatter.string(from: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(days.enumerated()), id: \.element.id) { index, day in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text(dayTitle(day.date))
                            .font(BoardFont.sans(13, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 8)
                        HStack(spacing: 5) {
                            Text(hideAmounts ? "••••" : UsageFormat.tokens(day.tokenCount))
                                .foregroundStyle(ClaudePalette.ink)
                            if let dayCost = day.estimatedCostUSD {
                                Text("·")
                                    .foregroundStyle(ClaudePalette.tertiaryInk)
                                CurrencyCostText(amount: dayCost, hideAmounts: hideAmounts)
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                        }
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .monospacedDigit()
                    }

                    ForEach(day.models) { model in
                        HStack(spacing: 10) {
                            ModelIcon(name: model.name, providerID: model.providerID, size: 26)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.name)
                                    .font(BoardFont.sans(13.5))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(model.source + " · " + (hideAmounts ? "••• 次请求" : "\(model.requestCount) 次请求"))
                                    .font(BoardFont.sans(11.5))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(hideAmounts ? "••••" : UsageFormat.tokens(model.tokenCount))
                                    .font(BoardFont.sans(13.5, weight: .medium))
                                    .foregroundStyle(ClaudePalette.ink)
                                if let cost = model.estimatedCostUSD {
                                    CurrencyCostText(amount: cost, hideAmounts: hideAmounts)
                                        .font(BoardFont.sans(11.5))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                            }
                            .monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if index + 1 < days.count {
                    ClaudeDivider()
                }
            }
        }
        .claudeCard(padded: true)
    }
}

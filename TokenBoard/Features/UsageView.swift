import SwiftUI

private enum UsageScope: String, CaseIterable, Identifiable {
    case all = "全部", t3 = "T3 Code", extra = "其他来源"
    var id: String { rawValue }
}

struct UsageView: View {
    let store: DashboardStore
    var fixedProvider: ProviderAccount? = nil
    var fixedBalance: BalanceAccount? = nil
    @State private var period: UsagePeriod
    @State private var selectedProviderID: String?
    @State private var selectedModel: String?
    @State private var scope: UsageScope = .all
    @State private var window: T3UsageWindow = .month
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.claudeNavigationSafeAreaCompensation) private var navigationSafeAreaCompensation

    init(
        store: DashboardStore,
        fixedProvider: ProviderAccount? = nil,
        fixedBalance: BalanceAccount? = nil,
        initialPeriod: UsagePeriod = .today
    ) {
        self.store = store
        self.fixedProvider = fixedProvider
        self.fixedBalance = fixedBalance
        _period = State(initialValue: initialPeriod)
    }

    @AppStorage(BoardPreference.hideAmounts, store: SharedStorage.preferences) private var hideAmounts = false
    private func summary(_ snapshot: DashboardSnapshot?, scope: UsageScope, provider: String?) -> UsageSummary? {
        switch scope {
        case .all: snapshot?.usageSummary(for: period, providerID: provider)
        case .extra: snapshot?.usageOutsideT3(for: period, providerID: provider)
        case .t3: snapshot?.t3Summary(for: window, providerID: provider, model: selectedModel)
        }
    }

    var body: some View {
        // 一次绘制只合并一次网关、直连与 T3 账本。
        let snapshot = store.snapshot
        let hasScopes = fixedProvider == nil && fixedBalance == nil && snapshot?.t3Windows != nil
        let currentScope: UsageScope = hasScopes ? scope : .all
        let candidates = snapshot?.availableUsageProviders ?? []
        let sources = currentScope == .t3 ? snapshot?.t3Windows : snapshot?.usage
        let matchingIDs = Set((sources ?? []).flatMap(\.models).filter {
            currentScope != .extra || !$0.id.hasPrefix("t3:")
        }.map(\.providerID))
        let availableProviders = currentScope == .all ? candidates : candidates.filter { matchingIDs.contains($0.id) }
        let activeSelection = selectedProviderID.flatMap { id in
            availableProviders.contains(where: { $0.id == id }) ? id : nil
        }
        let providerID = fixedProvider?.id ?? fixedBalance?.id ?? activeSelection
        let summary = summary(snapshot, scope: currentScope, provider: providerID)
        let isQuotaOnlyProvider = (fixedProvider?.id == "grok" || fixedProvider?.id == "museai")
            && !candidates.contains { $0.id == fixedProvider?.id }
        let scopeName = fixedProvider?.displayName ?? fixedBalance?.name
            ?? availableProviders.first(where: { $0.id == activeSelection })?.name ?? "全部来源"
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                    if snapshot?.isDemo == true { DemoNotice() }
                    if snapshot != nil, let error = store.errorMessage {
                        Text(error).font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk).padding(.leading, 4)
                    } else if let warning = store.cacheWarningMessage {
                        Text(warning).font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk).padding(.leading, 4)
                    }
                    if hasScopes {
                        ClaudeSegmentedPicker(options: UsageScope.allCases, selection: $scope, title: \.rawValue)
                        if currentScope == .t3 {
                            t3Filters(snapshot, providerID: providerID, name: scopeName)
                        } else if activeSelection != nil {
                            Text(scopeName).font(BoardFont.sans(13)).foregroundStyle(ClaudePalette.secondaryInk)
                        }
                    }
                    if snapshot?.staleSources?.contains("t3") == true {
                        Text("T3 用量尚未完整更新，当前显示可用记录。")
                            .font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    if let fixedProvider {
                        let account = snapshot?.accounts.first(where: { $0.id == fixedProvider.id }) ?? fixedProvider
                        ViewThatFits(in: .horizontal) {
                            if verticalSizeClass == .compact {
                                HStack(alignment: .top, spacing: 12) {
                                    section("订阅额度") { ProviderCard(account: account, showsChevron: false) }
                                    section("详情") { ProviderDetailsCard(name: account.displayName, plan: account.displayPlan, observedAt: account.observedAt, resetCredits: account.resetCredits, showsResetCredits: account.resetCredits != nil || account.id == "codex") }
                                }
                            }
                            VStack(alignment: .leading, spacing: 20) {
                                section("订阅额度") { ProviderCard(account: account, showsChevron: false) }
                                section("详情") { ProviderDetailsCard(name: account.displayName, plan: account.displayPlan, observedAt: account.observedAt, resetCredits: account.resetCredits, showsResetCredits: account.resetCredits != nil || account.id == "codex") }
                            }
                        }
                    }
                    if let fixedBalance {
                        let account = snapshot?.balances.first(where: { $0.id == fixedBalance.id }) ?? fixedBalance
                        if verticalSizeClass == .compact {
                            HStack(alignment: .top, spacing: 12) {
                                section("积分与余额") { BalanceCard(account: account, hideAmounts: hideAmounts, showsTotal: true) }
                                section("详情") { ProviderDetailsCard(name: account.name, plan: account.plan, observedAt: account.observedAt, expiresAt: account.expiresAt) }
                            }
                        } else {
                            section("积分与余额") { BalanceCard(account: account, hideAmounts: hideAmounts, showsTotal: true) }
                            section("详情") { ProviderDetailsCard(name: account.name, plan: account.plan, observedAt: account.observedAt, expiresAt: account.expiresAt) }
                        }
                    }
                    if isQuotaOnlyProvider {
                        EmptyView()
                    } else if currentScope == .t3 {
                        ClaudeSegmentedPicker(options: T3UsageWindow.allCases, selection: $window,
                                              identifier: "usage.t3.window", title: \.title)
                    } else if fixedProvider == nil && fixedBalance == nil && currentScope == .all {
                        if let activity = snapshot?.dailyActivity {
                            DailyActivityView(activity: activity, providerID: providerID, hideAmounts: hideAmounts)
                        }
                        if let snapshot, let activity = snapshot.monthlyActivity ?? snapshot.dailyActivity {
                            NavigationLink {
                                MonthlyUsagePage(store: store, activity: activity, providerID: providerID, hideAmounts: hideAmounts)
                            } label: {
                                MonthlyUsageEntry(activity: activity, providerID: providerID, hideAmounts: hideAmounts)
                            }.buttonStyle(.plain)
                        }
                        periodPicker
                    } else {
                        periodPicker
                    }
                    if fixedProvider?.id == "kiro" {
                        if let usage = snapshot?.kiroUsage?.first(where: { $0.period == period }) {
                            KiroUsageCards(usage: usage, hideAmounts: hideAmounts)
                        } else {
                            BoardUnavailable(title: "用量暂不可用", message: "暂时无法读取 Kiro CLI 会话记录。")
                                .frame(maxWidth: .infinity, minHeight: 200)
                        }
                    } else if !isQuotaOnlyProvider, let summary {
                        if summary.models.isEmpty {
                            BoardUnavailable(title: "暂无用量", message: "所选来源在这个周期暂无记录。")
                                .frame(maxWidth: .infinity, minHeight: 240)
                        } else {
                            if verticalSizeClass == .compact {
                                HStack(alignment: .top, spacing: 12) {
                                    UsageSummaryCard(summary: summary, hideAmounts: hideAmounts, asOf: snapshot?.generatedAt ?? .now).frame(maxWidth: .infinity, alignment: .top)
                                    section("使用分析") { UsageInsightsCard(summary: summary, hideAmounts: hideAmounts) }
                                }
                            } else {
                                UsageSummaryCard(summary: summary, hideAmounts: hideAmounts, asOf: snapshot?.generatedAt ?? .now)
                                section("使用分析") { UsageInsightsCard(summary: summary, hideAmounts: hideAmounts) }
                            }
                            ClaudeSectionHeader(title: "模型明细", leading: 4, top: 2, bottom: 0)
                            ModelBreakdownCard(summary: summary, hideAmounts: hideAmounts)
                        }
                    } else if currentScope == .t3 {
                        BoardUnavailable(title: "小时用量暂不可用", message: "下拉刷新，或切换到按天统计。")
                    } else if !isQuotaOnlyProvider, store.isLoading {
                        VStack(spacing: 12) {
                            SkeletonCard(lines: [0.35, 0.6, 0.9], height: 180)
                            SkeletonCard(lines: [0.3, 0.9, 0.8, 0.8], height: 160)
                        }.accessibilityElement().accessibilityLabel("正在载入用量")
                    } else if !isQuotaOnlyProvider, let error = store.errorMessage {
                        Text(error).foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    UsageUpdatedFooter(store: store)
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 28 + navigationSafeAreaCompensation.bottom)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(
                title: fixedProvider == nil && fixedBalance == nil ? "详细用量" : scopeName,
                leading: .back { dismiss() }
            ) {
                if fixedProvider == nil && fixedBalance == nil && !availableProviders.isEmpty {
                    ClaudeCircleMenuButton(accessibilityLabel: "筛选来源，当前\(scopeName)") {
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
        .contentMargins(.bottom, 20, for: .scrollContent)
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: scope) { _, _ in
            selectedProviderID = nil
            selectedModel = nil
        }
        .onChange(of: selectedProviderID) { _, _ in selectedModel = nil }
        .onChange(of: availableProviders.map(\.id)) { _, ids in
            if let selectedProviderID, !ids.contains(selectedProviderID) { self.selectedProviderID = nil }
        }
        .refreshable { await store.refresh() }
    }

    private func t3Filters(_ snapshot: DashboardSnapshot?, providerID: String?, name: String) -> some View {
        let models = Set((snapshot?.t3Windows ?? []).flatMap(\.models)
            .filter { providerID == nil || $0.providerID == providerID }.map(\.name)).sorted()
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(name).lineLimit(1)
                Spacer(minLength: 8)
                Menu {
                    Button("全部模型") { selectedModel = nil }
                    ForEach(models, id: \.self) { model in
                        Button(model) { selectedModel = model }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(selectedModel ?? "全部模型").lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2)
                    }
                }
            }
            Text("仅含当前 T3 主机 · " + (snapshot?.timeZone ?? TimeZone.current.identifier))
                .font(BoardFont.sans(12))
        }
        .font(BoardFont.sans(13))
        .foregroundStyle(ClaudePalette.secondaryInk)
        .onChange(of: models) { _, values in
            if let selectedModel, !values.contains(selectedModel) { self.selectedModel = nil }
        }
    }

    private var periodPicker: some View {
        ClaudeSegmentedPicker(
            options: UsagePeriod.allCases,
            selection: $period,
            compact: false,
            identifier: fixedProvider == nil && fixedBalance == nil ? "usage.period" : "provider.period",
            title: \.rawValue
        )
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ClaudeSectionHeader(title: title, leading: 4, top: 0, bottom: 0)
            content()
        }.frame(maxWidth: .infinity, alignment: .topLeading)
    }

}

private struct KiroUsageCards: View {
    let usage: KiroUsage
    let hideAmounts: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 16) {
                Text(usage.period.rawValue + "积分用量")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(hideAmounts ? "••••" : UsageFormat.amount(usage.credits))
                        .font(BoardTheme.number(46))
                        .tracking(0.4)
                        .foregroundStyle(ClaudePalette.ink)
                    Text("积分")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                ClaudeDivider()
                HStack {
                    Text("模型请求次数").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(hideAmounts ? "•••" : usage.requests.formatted())
                        .foregroundStyle(ClaudePalette.ink)
                        .monospacedDigit()
                }.font(BoardFont.sans(13))
                Text("基于本机 Kiro CLI 会话记录统计")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }.claudeCard(padded: true)
            ClaudeSectionHeader(title: "模型明细", leading: 4, top: 2, bottom: 0)
            if usage.models.isEmpty {
                BoardUnavailable(title: "暂无用量")
                    .frame(maxWidth: .infinity, minHeight: 140)
            } else {
                VStack(spacing: 14) {
                    ForEach(Array(usage.models.enumerated()), id: \.offset) { index, model in
                        HStack(spacing: 12) {
                            ModelIcon(name: model.name, providerID: "kiro")
                            VStack(alignment: .leading, spacing: 3) {
                                Text(model.name)
                                    .font(BoardFont.sans(15, weight: .medium))
                                    .foregroundStyle(ClaudePalette.ink)
                                Text(hideAmounts ? "••• 次请求" : "\(model.requests) 次请求")
                                    .font(BoardFont.sans(12))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                            Spacer()
                            Text(hideAmounts ? "••••" : UsageFormat.amount(model.credits) + " 积分")
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .monospacedDigit()
                        }
                        if index + 1 < usage.models.count {
                            ClaudeDivider()
                        }
                    }
                    ClaudeDivider()
                    Text("会话记录未提供每次请求对应的模型，暂无法细分。")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.claudeCard(padded: true)
            }
        }
    }
}

struct UsageSummaryCard: View {
    let summary: UsageSummary
    let hideAmounts: Bool
    var asOf: Date = .now
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text((summary.window.map { "近 " + $0.title } ?? summary.period.rawValue) + "总用量")
                .font(BoardFont.sans(14))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Text(hideAmounts ? "••••" : summary.tokens)
                .font(BoardTheme.number(42))
                .tracking(0.3)
                .foregroundStyle(ClaudePalette.ink)
                .contentTransition(.numericText())
                .accessibilityIdentifier("usage.detail.total")
            if summary.models.contains(where: { $0.tokenCount > 0 && $0.bucketTokens.isEmpty }) {
                Text("小时分布尚未完整更新").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
            } else {
                UsageRangeChart(summary: summary, hideAmounts: hideAmounts, asOf: asOf)
            }
            ClaudeDivider()
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(summary.hasUnpricedModels ? "估算费用 · 部分价格待填写" : "估算费用")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    CurrencyCostText(amount: summary.estimatedCost, hideAmounts: hideAmounts)
                        .font(BoardTheme.number(22))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("usage.detail.cost")
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 4) {
                    Text("请求次数")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "•••" : summary.requests)
                        .font(BoardTheme.number(22))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("usage.detail.requests")
                }
            }
            if summary.hasWorkBuddyModels {
                ClaudeDivider()
                HStack {
                    Text("WorkBuddy 积分 · 估算").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(hideAmounts ? "••••" : summary.estimatedPoints.map { UsageFormat.amount($0) + " 积分" } ?? "—")
                        .foregroundStyle(ClaudePalette.ink)
                        .monospacedDigit()
                }.font(BoardFont.sans(13))
            }
        }.claudeCard(padded: true)
    }
}

private struct UsageRangeChart: View {
    let summary: UsageSummary
    let hideAmounts: Bool
    let asOf: Date
    @State private var selectedRange: ClosedRange<Date> = Date.distantPast...Date.distantFuture

    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = summary.timeZone.flatMap(TimeZone.init(identifier:)) ?? .autoupdatingCurrent
        calendar.locale = Locale(identifier: "zh_CN")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    private var samples: [RangeLens.Sample] {
        let start: Date
        let component: Calendar.Component
        switch summary.period {
        case .today:
            start = calendar.startOfDay(for: asOf)
            component = .hour
        case .week:
            start = calendar.dateInterval(of: .weekOfYear, for: asOf)?.start ?? calendar.startOfDay(for: asOf)
            component = .day
        case .month:
            start = calendar.dateInterval(of: .month, for: asOf)?.start ?? calendar.startOfDay(for: asOf)
            component = .day
        }
        return summary.bucketTotals.enumerated().compactMap { index, total in
            calendar.date(byAdding: component, value: index, to: summary.bucketStart ?? start).map { RangeLens.Sample(date: $0, value: Double(total)) }
        }
    }

    var body: some View {
        if hideAmounts {
            Text("用量图表已隐藏").font(BoardFont.sans(13)).foregroundStyle(ClaudePalette.secondaryInk)
                .frame(maxWidth: .infinity, minHeight: 140)
        } else {
            RangeLens(
                samples: samples, selection: $selectedRange, summary: .total, unit: "Token",
                minimumSpan: 1, showsAverage: false,
                messages: .init(average: "区间平均", total: "选中区间", maximum: "区间最高", minimum: "区间最低", averageMark: "均值", range: "选择区间", chart: "区间用量", dateAxis: "时间", empty: "暂无用量", widen: "扩大范围", narrow: "缩小范围", showAll: "显示全部", showPrevious: "返回原范围", hint: "左右滑动移动区间，拖动两端调整范围。"),
                style: .init(accent: BoardTheme.accent, accentInk: .white, text: BoardTheme.accent,
                             secondary: ClaudePalette.secondaryInk, tertiary: ClaudePalette.placeholderInk, dim: BoardTheme.accent.opacity(0.24),
                             grid: ClaudePalette.separator, track: ClaudePalette.composerPlusFill.opacity(0.65),
                             chartHeight: 140, numeralSize: 26),
                valueLabel: { UsageFormat.tokens(Int($0)) }
            )
            .environment(\.calendar, calendar)
            .environment(\.locale, Locale(identifier: "zh_CN"))
            .id(summary.period)
            .onAppear { resetRange() }
            .onChange(of: summary.period) { _, _ in resetRange() }
            .onChange(of: samples.map(\.date)) { _, _ in resetRange() }
        }
    }

    private func resetRange() {
        guard let first = samples.first?.date, let last = samples.last?.date else { return }
        selectedRange = first...last
    }
}

struct ModelBreakdownCard: View {
    let summary: UsageSummary
    let hideAmounts: Bool
    var body: some View {
        VStack(spacing: 16) {
            ForEach(Array(summary.models.enumerated()), id: \.element.id) { index, model in
                VStack(spacing: 9) {
                    HStack {
                        ModelIcon(name: model.name, providerID: model.providerID)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(model.name)
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Text("\(UsageSourcePolicy.name(model.source, provider: model.providerID)) · " + (hideAmounts ? "••• 次请求" : "\(model.requestCount) 次请求"))
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(hideAmounts ? "••••" : model.tokens)
                                .font(BoardFont.sans(15, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(ClaudePalette.ink)
                            CurrencyCostText(amount: model.estimatedCostUSD, hideAmounts: hideAmounts)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            if model.providerID == "workbuddy" {
                                Text(hideAmounts ? "•••• 积分" : model.estimatedPoints.map { UsageFormat.amount($0) + " 积分 · 估算" } ?? "积分暂不可用")
                                    .font(BoardFont.sans(12))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                        }
                    }
                    ClaudeProgressBar(
                        fraction: summary.share(for: model),
                        tint: BoardTheme.accent.opacity(0.88),
                        height: 6
                    )
                    if let input = model.inputTokens, let output = model.outputTokens {
                        HStack {
                            Text("输入 " + (hideAmounts ? "••••" : UsageFormat.tokens(input)))
                            Spacer()
                            Text("输出 " + (hideAmounts ? "••••" : UsageFormat.tokens(output)))
                        }.font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }.accessibilityIdentifier("model.\(model.id)")
                if index + 1 < summary.models.count {
                    ClaudeDivider()
                }
            }
        }.claudeCard(padded: true)
    }
}


struct UsageInsightsCard: View {
    let summary: UsageSummary
    let hideAmounts: Bool

    private var average: String {
        guard summary.requestCount > 0 else { return "—" }
        return UsageFormat.tokens(summary.tokenCount / summary.requestCount)
    }

    private var topModel: ModelUsage? {
        summary.models.max { $0.tokenCount < $1.tokenCount }
    }

    private func total(_ key: KeyPath<ModelUsage, Int?>) -> Int? {
        let values = summary.models.compactMap { $0[keyPath: key] }
        return values.count == summary.models.count ? values.reduce(0, +) : nil
    }

    private var comparison: String {
        guard let previous = summary.previousTokenCount, previous > 0 else { return "暂无对比" }
        let change = (Double(summary.tokenCount) - Double(previous)) / Double(previous) * 100
        return String(format: "%+.1f%%", change)
    }

    private var peak: String {
        let values = summary.bucketTotals
        guard let highest = values.max(), highest > 0,
              let index = values.firstIndex(of: highest) else { return "—" }
        if let start = summary.bucketStart {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = summary.timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
            let date = calendar.date(byAdding: summary.period == .today ? .hour : .day, value: index, to: start) ?? start
            if summary.period == .today {
                return String(format: "%02d:%02d", calendar.component(.hour, from: date), calendar.component(.minute, from: date))
            }
            if summary.window != nil { return "\(calendar.component(.month, from: date)) 月 \(calendar.component(.day, from: date)) 日" }
        }
        switch summary.period {
        case .today: return String(format: "%02d:00", index)
        case .week:
            let weekdays = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
            return weekdays.indices.contains(index) ? weekdays[index] : "第 \(index + 1) 天"
        case .month: return "\(index + 1) 日"
        }
    }

    private func value(_ number: Int?) -> String {
        hideAmounts ? "••••" : number.map(UsageFormat.tokens) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("平均每次请求")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "••••" : average)
                        .font(BoardTheme.number(25))
                        .foregroundStyle(ClaudePalette.ink)
                }
                Spacer(minLength: 16)
                VStack(alignment: .trailing, spacing: 6) {
                    Text("Token 最多模型占比")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(hideAmounts ? "•••" : topModel.map { "\(Int((summary.share(for: $0) * 100).rounded()))%" } ?? "—")
                        .font(BoardTheme.number(25))
                        .foregroundStyle(ClaudePalette.ink)
                }
            }
            if let topModel {
                ClaudeDivider()
                HStack {
                    Text("Token 最多模型").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer(minLength: 16)
                    Text(topModel.name)
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                }.font(BoardFont.sans(13))
            }
            ClaudeDivider()
            if summary.window == nil {
                HStack {
                    Text(summary.models.contains { $0.id.hasPrefix("t3:") } ? "对比上周期对应日期" : "对比上周期同时段")
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(hideAmounts ? "•••" : comparison)
                        .foregroundStyle(ClaudePalette.ink)
                        .monospacedDigit()
                }.font(BoardFont.sans(13))
            }
            HStack {
                Text("峰值时段").foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text(peak)
                    .foregroundStyle(ClaudePalette.ink)
                    .monospacedDigit()
            }.font(BoardFont.sans(13))
            HStack {
                Text(summary.period == .today ? "活跃小时" : "活跃天数").foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text(hideAmounts ? "•••" : "\(summary.bucketTotals.filter { $0 > 0 }.count)")
                    .foregroundStyle(ClaudePalette.ink)
                    .monospacedDigit()
            }.font(BoardFont.sans(13))
            if let input = total(\.inputTokens), let output = total(\.outputTokens),
               let read = total(\.cacheReadTokens), let write = total(\.cacheWriteTokens) {
                let uncachedInput = max(0, input - read - write)
                ClaudeDivider()
                HStack {
                    Text("Token 构成")
                        .font(BoardFont.sans(15, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer()
                    Text(hideAmounts ? "缓存占输入 •••" : input > 0 ? "缓存占输入 \(Int((Double(read) / Double(input) * 100).rounded()))%" : "缓存占输入 —")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                tokenCompositionBar(uncached: uncachedInput, cacheRead: read, cacheWrite: write, output: output)
                metric("未缓存输入", uncachedInput, dot: BoardTheme.accent)
                metric("缓存读取", read, dot: Color(red: 0.36, green: 0.55, blue: 0.45))
                metric("缓存写入", write, dot: Color(red: 0.80, green: 0.58, blue: 0.28))
                metric("输出", output, dot: Color(red: 0.34, green: 0.49, blue: 0.67))
                metric("其中推理", total(\.reasoningTokens), dot: nil)
            }
        }.claudeCard(padded: true)
    }

    private func tokenCompositionBar(uncached: Int, cacheRead: Int, cacheWrite: Int, output: Int) -> some View {
        let segments: [(value: Int, color: Color)] = [
            (uncached, BoardTheme.accent),
            (cacheRead, Color(red: 0.36, green: 0.55, blue: 0.45)),
            (cacheWrite, Color(red: 0.80, green: 0.58, blue: 0.28)),
            (output, Color(red: 0.34, green: 0.49, blue: 0.67))
        ].filter { $0.value > 0 }
        let total = max(1, segments.reduce(0) { $0 + $1.value })
        return Canvas { context, size in
            guard !segments.isEmpty else {
                context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2),
                             with: .color(ClaudePalette.composerPlusFill))
                return
            }
            let gap: CGFloat = segments.count > 1 ? 3 : 0
            let minSeg: CGFloat = 5
            let usable = max(0, size.width - gap * CGFloat(segments.count - 1))
            let extra = max(0, usable - minSeg * CGFloat(segments.count))
            var x: CGFloat = 0
            for seg in segments {
                let ratio = CGFloat(seg.value) / CGFloat(total)
                let width = minSeg + extra * ratio
                let rect = CGRect(x: x, y: 0, width: min(width, max(0, size.width - x)), height: size.height)
                context.fill(Path(roundedRect: rect, cornerRadius: size.height / 2), with: .color(seg.color))
                x += width + gap
            }
        }
        .frame(height: 6)
        .clipShape(Capsule())
        .accessibilityHidden(true)
    }

    private func metric(_ title: String, _ count: Int?, dot: Color?) -> some View {
        HStack(spacing: 8) {
            if let dot {
                Circle().fill(dot).frame(width: 6, height: 6)
            }
            Text(title).foregroundStyle(ClaudePalette.secondaryInk)
            Spacer()
            Text(value(count))
                .foregroundStyle(ClaudePalette.ink)
                .monospacedDigit()
        }.font(BoardFont.sans(13))
    }
}

/// 统一使用 Claude 风格空状态卡片，保持与全 App 一致的暖纸质感。
private struct BoardUnavailable: View {
    let title: String
    var message: String? = nil
    var body: some View {
        ClaudeEmptyStateView(
            icon: .chart,
            title: title,
            message: message,
            style: .card
        )
    }
}

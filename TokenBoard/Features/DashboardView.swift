import SwiftUI

struct DashboardView: View {
    let store: DashboardStore
    var stage: AppConnectionStage? = nil
    var showLANNotice = true
    var onOpenConnectors: (() -> Void)?
    var onOpenChatChannel: (() -> Void)?
    var onPaired: (() -> Void)?
    var onDismissLANNotice: (() -> Void)?
    @State private var showsQRScanner = false
    @State private var showsLinkPairing = false
    @State private var showsT3Pairing = false
    var onOpenSidebar: (() -> Void)? = nil
    @State private var detailPeriod: UsagePeriod?
    @State private var showsPricingPage = false
    @State private var pricingInitialTab: ModelPricingView.PageTab = .prices
    @State private var showsSourcesSheet = false
    @AppStorage(BoardPreference.hideAmounts, store: SharedStorage.preferences) private var hideAmounts = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight

    var body: some View {
        if onOpenSidebar != nil {
            NavigationStack {
                dashboardBody
            }
            .task {
                if store.snapshot == nil && !store.isLoading {
                    await store.load()
                }
            }
        } else {
            dashboardBody
                .background(ClaudeInteractivePopEnabler(enabled: true))
        }
    }

    private var dashboardBody: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if onOpenSidebar != nil {
                        Text("用量")
                            .font(BoardFont.sans(28, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 4)
                            .padding(.top, 6)
                            .padding(.bottom, 16)
                            .accessibilityAddTraits(.isHeader)
                    }
                    topNotice
                    if stage == .unpaired && store.snapshot?.isDemo != true {
                        onboardingCard
                    } else if let snapshot = store.snapshot {
                        UsageHeroSection(snapshot: snapshot, hideAmounts: hideAmounts) { selectedPeriod in
                            detailPeriod = selectedPeriod
                        }
                        if let directBalance = store.directBalance {
                            BalanceCard(account: directBalance, hideAmounts: hideAmounts, showsChevron: false).padding(.top, 12)
                        }
                        if stage == .directOnly, let activity = snapshot.dailyActivity {
                            DailyActivityView(activity: activity, providerID: DirectChatUsageStore.providerID, hideAmounts: hideAmounts)
                                .padding(.top, 12)
                        }
                        if !snapshot.accounts.isEmpty {
                            ClaudeSectionHeader(title: "订阅额度", leading: 4, top: 22, bottom: 8)
                            VStack(spacing: 0) {
                                ForEach(Array(snapshot.accounts.enumerated()), id: \.element.id) { index, account in
                                    NavigationLink {
                                        UsageView(store: store, fixedProvider: account)
                                    } label: {
                                        ProviderGroupedRow(account: account)
                                    }
                                    .buttonStyle(PressFeedback())
                                    .accessibilityIdentifier("account.\(account.id)")
                                    if index + 1 < snapshot.accounts.count {
                                        ClaudeDivider(leading: 20, trailing: 20)
                                    }
                                }
                            }
                            .claudeCard()
                        }
                        if stage != .directOnly {
                            ClaudeSectionHeader(title: "积分与余额", leading: 4, top: 22, bottom: 8)
                            if !snapshot.balances.isEmpty {
                                BalanceOverviewGrid(store: store, balances: snapshot.balances, hideAmounts: hideAmounts)
                            } else {
                                Button {
                                    ClaudeHaptics.impact()
                                    pricingInitialTab = .sources
                                    showsPricingPage = true
                                } label: {
                                    HStack(spacing: 10) {
                                        ClaudeGlyph.plus.sized(18)
                                            .foregroundStyle(BoardTheme.accent)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("添加 API 余额或机场订阅")
                                                .font(BoardFont.sans(14.5, weight: .medium))
                                                .foregroundStyle(ClaudePalette.ink)
                                            Text("支持 DeepSeek、中转站自动探测与订阅扫码")
                                                .font(BoardFont.sans(12))
                                                .foregroundStyle(ClaudePalette.tertiaryInk)
                                        }
                                        Spacer()
                                        ClaudeGlyph.chevron.sized(11)
                                            .foregroundStyle(ClaudePalette.tertiaryInk)
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 16)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .claudeCard()
                            }
                        }
                        bottomUpdatedFooter(snapshot: snapshot)
                            .padding(.top, 20)
                            .id("dashboard.scroll.footer")
                    } else if !store.isLoading, let error = store.refreshFailureMessage {
                        ClaudeEmptyStateView(
                            icon: .wifi,
                            iconTint: BoardTheme.accent,
                            title: "暂时无法载入用量",
                            message: error,
                            style: .card,
                            primaryTitle: "重试",
                            primaryAction: { Task { await store.load(force: true) } },
                            secondaryTitle: onOpenConnectors != nil ? "检查连接设置" : nil,
                            secondaryAction: onOpenConnectors
                        )
                        .padding(.top, 24)
                    } else {
                        OverviewSkeleton()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, onOpenSidebar != nil ? 0 : 10)
                .padding(.bottom, 24 + bottomBarHeight)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .task(id: store.snapshot?.generatedAt) {
                #if DEBUG
                guard store.snapshot != nil,
                      ProcessInfo.processInfo.arguments.contains("--claude-usage-bottom") else { return }
                try? await Task.sleep(for: .milliseconds(200))
                var tx = Transaction()
                tx.disablesAnimations = true
                withTransaction(tx) {
                    scrollProxy.scrollTo("dashboard.scroll.footer", anchor: .bottom)
                }
                #endif
            }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let onOpenSidebar {
                ClaudeFloatingHeaderBar(leading: .menu(onOpenSidebar), showsBlurBackdrop: true) {
                    if stage != .unpaired && stage != .directOnly {
                        ClaudeCircleIconButton(accessibilityLabel: "价格与来源") {
                            ClaudeHaptics.impact()
                            pricingInitialTab = .prices
                            showsPricingPage = true
                        } label: {
                            ClaudeGlyph.bill.sized(20)
                                .foregroundStyle(ClaudePalette.iconInk)
                        }
                    }
                }
            }
        }
        .refreshable { await store.refresh() }
        .boardBackground()
        .navigationTitle(onOpenSidebar != nil ? "" : "账单")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .toolbar(onOpenSidebar != nil ? .hidden : .visible, for: .navigationBar)
        .toolbar {
            if onOpenSidebar == nil {
                ToolbarItem(placement: .topBarLeading) {
                    ClaudeToolbarBackButton(accessibilityLabel: "返回设置") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        ClaudeHaptics.impact()
                        showsPricingPage = true
                    } label: {
                        ClaudeGlyph.bill.sized(20)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                    .accessibilityLabel("模型价格")
                }
            }
        }
        .onAppear {
            #if DEBUG
            let args = ProcessInfo.processInfo.arguments
            if args.contains("--claude-pricing-demo") || args.contains("--claude-pricing-editor-demo") {
                showsPricingPage = true
            }
            if args.contains("--claude-usage-detail-demo") {
                detailPeriod = .today
            }
            if args.contains("--claude-sources-demo") {
                showsSourcesSheet = true
            }
            #endif
        }
        .fullScreenCover(isPresented: $showsQRScanner) {
            CodeQRScannerSheet(onPaired: { _ in onPaired?() }, onSwitchToLink: { showsLinkPairing = true })
        }
        .sheet(isPresented: $showsLinkPairing) {
            CodeLinkPairingSheet { _ in onPaired?() }
        }
        .sheet(isPresented: $showsT3Pairing) {
            T3PairingSheet { onPaired?() }
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(isPresented: $showsSourcesSheet) {
            BalanceSourcesSheet(dashboardStore: store)
        }
        .navigationDestination(item: $detailPeriod) { selectedPeriod in
            UsageView(store: store, initialPeriod: selectedPeriod)
        }
        .navigationDestination(isPresented: $showsPricingPage) {
            ModelPricingView(dashboardStore: store, initialTab: pricingInitialTab)
        }
        .accessibilityIdentifier("overview.screen")
        }
    }

    private var onboardingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label { Text("连接你的 Mac") } icon: { ClaudeGlyph.laptop.sized(18) }
                .font(BoardFont.sans(20, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
            Text("直接配对 T3，或在 Mac 终端运行 `tbcode link` 扫码/粘贴链接查看用量与额度。")
                .font(BoardFont.sans(14))
                .foregroundStyle(ClaudePalette.secondaryInk)
            CodePairingActions(
                scanTitle: "扫码配对 Mac", linkTitle: "粘贴链接配对",
                onScan: { showsQRScanner = true }, onPaste: { showsLinkPairing = true }
            )
            Button {
                ClaudeHaptics.impact()
                showsT3Pairing = true
            } label: {
                Text("直接配对 T3（无需 tbcode）")
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
                    .frame(maxWidth: .infinity, minHeight: 42)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Button {
                ClaudeHaptics.impact()
                onOpenChatChannel?()
            } label: {
                Text("仅用手机直连 API 对话")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(20)
        .claudeCard()
    }

    @ViewBuilder private var topNotice: some View {
        if store.snapshot?.isDemo == true {
            DemoNotice()
                .padding(.bottom, 12)
        } else if stage == .directOnly {
            ConnectionNoticeBanner(message: "当前仅统计直连对话 · 连接 Mac 查看全机 CLI 额度",
                                   action: onOpenConnectors)
                .padding(.bottom, 14)
        } else {
            if stage == .t3Only && !T3Settings.hasRemoteRoute && showLANNotice {
                ConnectionNoticeBanner(message: "当前 T3 仅局域网连接，离开 Wi-Fi 后将无法刷新 · 点击添加隧道线路",
                                       action: onOpenConnectors, onDismiss: onDismissLANNotice)
                    .padding(.bottom, 14)
            } else if stage == .lanOnly && showLANNotice {
                ConnectionNoticeBanner(message: ConnectionNoticeBanner.lanMessage,
                                       action: onOpenConnectors, onDismiss: onDismissLANNotice)
                    .padding(.bottom, 14)
            }
            if store.hasRemoteSnapshot, let message = store.errorMessage {
                ConnectionNoticeBanner(message: message)
                    .padding(.bottom, 14)
            } else if store.snapshot != nil, let message = store.visibleStaleMessage {
                ConnectionNoticeBanner(message: message, onDismiss: {
                    ClaudeHaptics.impact()
                    store.dismissCurrentStaleSources()
                })
                .padding(.bottom, 14)
            }
        }
    }

    @ViewBuilder private func bottomUpdatedFooter(snapshot: DashboardSnapshot) -> some View {
        if !snapshot.isDemo {
            if let message = store.cacheWarningMessage {
                Text(message)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            UsageUpdatedFooter(store: store)
        }
    }
}

struct UsageUpdatedFooter: View {
    let updatedAt: Date?
    let isRefreshing: Bool

    init(store: DashboardStore) {
        updatedAt = store.snapshot?.generatedAt
        isRefreshing = store.isLoading
    }

    init(updatedAt: Date?, isRefreshing: Bool) {
        self.updatedAt = updatedAt
        self.isRefreshing = isRefreshing
    }

    var body: some View {
        HStack(spacing: 6) {
            Text("更新于 " + (updatedAt?.formatted(date: .omitted, time: .shortened) ?? "—"))
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
            if isRefreshing {
                ProgressView().controlSize(.mini).accessibilityLabel("正在刷新")
            }
        }
        .frame(maxWidth: .infinity, minHeight: 24, alignment: .center)
    }
}

enum AppConnectionStage: Equatable {
    case unpaired, directOnly, t3Only, lanOnly, remoteReady

    static var current: Self {
        guard ConnectionSettings.configured else {
            if T3Settings.isConfigured { return .t3Only }
            return DirectChatSettings.isConfigured ? .directOnly : .unpaired
        }
        let hasRemoteRoute = !ConnectionSettings.tailscaleURLText.isEmpty || !ConnectionSettings.tunnelURLText.isEmpty
            || ConnectionSettings.resolvedCandidateURLs().contains { ConnectionSettings.routeLabel(for: $0) != "局域网" }
        return hasRemoteRoute ? .remoteReady : .lanOnly
    }
}

struct ConnectionNoticeBanner: View {
    static let lanMessage = "当前仅局域网连接，离开 Wi-Fi 后将无法刷新 · 点击配置 Tailscale 或隧道"

    let message: String
    var action: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            if let action {
                Button(action: action) {
                    HStack(spacing: 8) {
                        text
                        ClaudeGlyph.chevron.sized(11)
                    }
                    .padding(.trailing, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } else {
                text.padding(.trailing, 16)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    ClaudeGlyph.close.sized(13)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭连接提示")
            }
        }
        .foregroundStyle(ClaudePalette.secondaryInk)
        .background(ClaudePalette.warmSand.opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var text: some View {
        Text(message)
            .font(BoardFont.sans(12))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 16)
            .padding(.vertical, 10)
    }
}

private struct ProviderGroupedRow: View {
    let account: ProviderAccount

    var body: some View {
        let windows = account.visibleWindows
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 11) {
                ProviderIcon(id: account.id, symbol: account.symbol, color: account.id == "claude" ? BoardTheme.accent : ClaudePalette.ink, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.displayName)
                        .font(BoardFont.sans(17, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    if let plan = account.displayPlan {
                        Text(plan)
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.tertiaryInk)
                    }
                }
                Spacer()
                ClaudeGlyph.chevron.sized(11)
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
            if windows.isEmpty {
                QuotaStatusPlaceholderRow(account: account)
            } else {
                VStack(spacing: 14) {
                    ForEach(Array(windows.enumerated()), id: \.element.id) { idx, window in
                        let hasTrackChange = idx > 0 &&
                            windows[idx - 1].quotaTrackKey(for: account.id) != window.quotaTrackKey(for: account.id)
                        CompactQuotaRow(window: window, providerID: account.id)
                            .padding(.top, hasTrackChange ? 4 : 0)
                    }
                }
            }
            if account.id == "kiro" {
                HStack {
                    Text("套餐剩余积分").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(account.creditRemaining.map { $0.formatted(.number.precision(.fractionLength(0...2))) } ?? "暂不可用")
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.ink)
                }.font(BoardFont.sans(13))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .contentShape(Rectangle())
    }
}

private struct QuotaStatusPlaceholderRow: View {
    let account: ProviderAccount

    var body: some View {
        let message = account.normalizedStatusMessage ?? "暂无额度数据"
        let isUpstream = account.isUpstreamIssue
        let accent = isUpstream ? Color(red: 0.71, green: 0.57, blue: 0.38) : ClaudePalette.placeholderInk
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(message)
                    .font(BoardFont.sans(13, weight: .medium))
                    .foregroundStyle(isUpstream ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 8)
                Text("—")
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
            ClaudeProgressBar(fraction: 0, tint: accent, height: 6)
        }
    }
}

private struct CompactQuotaRow: View {
    let window: QuotaWindow
    let providerID: String

    var body: some View {
        let title = window.displayTitle(for: providerID)
        let fraction = QuotaDisplay.fraction(remaining: window.remaining, showUsed: true)
        let percentText = QuotaDisplay.percentage(remaining: window.remaining, showUsed: true).map { "\($0)%" } ?? "—"
        let barColor = BoardTheme.quotaColor(remaining: window.remaining)

        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title)
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(window.resetText(at: context.date))
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                Text(percentText)
                    .font(BoardFont.sans(15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(barColor)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            if let fraction {
                ClaudeProgressBar(fraction: fraction, tint: barColor, height: 6)
            }
        }
    }
}

private struct BalanceOverviewGrid: View {
    let store: DashboardStore
    let balances: [BalanceAccount]
    let hideAmounts: Bool

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(balances.enumerated()), id: \.element.id) { index, account in
                link(account) {
                    CompactBalanceRow(account: account, hideAmounts: hideAmounts)
                }
                if index + 1 < balances.count {
                    ClaudeDivider(leading: 20, trailing: 20)
                }
            }
        }
        .claudeCard()
    }

    private func link<Content: View>(_ account: BalanceAccount, @ViewBuilder content: () -> Content) -> some View {
        NavigationLink {
            if account.id == "workbuddy" {
                UsageView(store: store, fixedBalance: account)
            } else {
                BalanceDetailView(store: store, account: account)
            }
        } label: { content() }
            .buttonStyle(PressFeedback())
            .accessibilityIdentifier("balance.\(account.id)")
    }
}

private struct CompactBalanceRow: View {
    let account: BalanceAccount
    let hideAmounts: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 11) {
                ProviderIcon(id: account.id, symbol: account.symbol, color: ClaudePalette.ink, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.name)
                        .font(BoardFont.sans(17, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    Text(account.caption)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                Spacer(minLength: 8)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(hideAmounts ? "••••" : account.formattedValue)
                        .font(BoardFont.sans(16, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.ink)
                    Text(account.unit)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                ClaudeGlyph.chevron.sized(11)
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
            if let remaining = account.remainingFraction {
                ClaudeProgressBar(
                    fraction: remaining,
                    tint: hideAmounts ? ClaudePalette.tertiaryInk : BoardTheme.quotaColor(remaining: remaining),
                    height: 6
                )
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .contentShape(Rectangle())
    }
}

private struct UsageHeroSection: View {
    let snapshot: DashboardSnapshot
    let hideAmounts: Bool
    let onOpenDetail: (UsagePeriod) -> Void
    @State private var period: UsagePeriod = .today

    var body: some View {
        if let usage = snapshot.usageSummary(for: period) {
            UsageHero(summary: usage, period: $period, hideAmounts: hideAmounts) {
                onOpenDetail(period)
            }
        }
    }
}

struct UsageHero: View {
    let summary: UsageSummary
    @Binding var period: UsagePeriod
    let hideAmounts: Bool
    var onOpenDetail: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                HStack(spacing: 5) {
                    Text("用量概览")
                        .font(BoardFont.sans(16, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                    if onOpenDetail != nil {
                        ClaudeGlyph.chevron.sized(11)
                            .foregroundStyle(ClaudePalette.tertiaryInk)
                    }
                }
                Spacer(minLength: 8)
                ClaudeSegmentedPicker(
                    options: UsagePeriod.allCases,
                    selection: $period,
                    compact: true,
                    title: \.rawValue
                )
            }

            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(hideAmounts ? "••••" : summary.tokens)
                        .font(BoardTheme.number(38))
                        .tracking(0.3)
                        .minimumScaleFactor(0.75)
                        .lineLimit(1)
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                        .accessibilityIdentifier("usage.total")
                    Text("Tokens")
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                Spacer(minLength: 8)
                MiniBarChart(values: summary.bars, highlighted: true)
                    .frame(width: 112, height: 46)
                    .padding(.bottom, 3)
                    .accessibilityLabel("\(period.rawValue)用量趋势")
            }

            ClaudeDivider()

            HStack {
                HStack(spacing: 6) {
                    Text(summary.hasUnpricedModels ? "估算费用 · 部分待填写" : "估算费用")
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    CurrencyCostText(amount: summary.estimatedCost, hideAmounts: hideAmounts)
                        .font(BoardFont.sans(13, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .contentTransition(.numericText())
                }
                Spacer()
                Text(hideAmounts ? "••• 次请求" : "\(summary.requests) 次请求")
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .contentTransition(.numericText())
            }
            .font(BoardFont.sans(13))

            if !breakdownItems.isEmpty {
                ClaudeDivider()
                UsageBreakdownSection(items: breakdownItems, hideAmounts: hideAmounts)
            }
        }
        .claudeCard(padded: true)
        .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .onTapGesture {
            onOpenDetail?()
        }
        .accessibilityAddTraits(onOpenDetail != nil ? .isButton : [])
    }

    private var breakdownItems: [(id: String, label: String, tokens: Int, color: Color)] {
        let grouped = Dictionary(grouping: summary.models) { $0.providerID }
        let totals = grouped.map { key, list in
            let sourceName = list.first?.source.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label = sourceName.isEmpty ? Self.providerLabel(key) : sourceName
            return (id: key, label: label, tokens: list.reduce(0) { $0 + $1.tokenCount })
        }
        .filter { $0.tokens > 0 }
        .sorted { $0.tokens > $1.tokens }

        let palette: [Color] = [
            BoardTheme.accent,
            Color(red: 0.80, green: 0.58, blue: 0.28),
            Color(red: 0.34, green: 0.49, blue: 0.67),
            Color(red: 0.36, green: 0.55, blue: 0.45)
        ]
        var items = Array(totals.prefix(4).enumerated()).map { idx, item in
            (id: item.id, label: item.label, tokens: item.tokens, color: palette[idx % palette.count])
        }
        if totals.count > 4 {
            let restTokens = totals.dropFirst(4).reduce(0) { $0 + $1.tokens }
            if restTokens > 0 {
                items.append((id: "_other", label: "其他", tokens: restTokens, color: ClaudePalette.tertiaryInk))
            }
        }
        return items
    }

    private static func providerLabel(_ id: String) -> String {
        switch id.lowercased() {
        case "codex": "Codex"
        case "claude": "Claude"
        case "claude_code", "claude-code": "Claude Code"
        case "antigravity": "Antigravity"
        case "workbuddy": "WorkBuddy"
        case "grok": "Grok"
        default: id.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

private struct UsageBreakdownSection: View {
    let items: [(id: String, label: String, tokens: Int, color: Color)]
    let hideAmounts: Bool

    private var total: Int {
        max(1, items.reduce(0) { $0 + $1.tokens })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("构成明细")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)

            Canvas { context, size in
                let count = items.count
                guard count > 0 else { return }
                let gap: CGFloat = count > 1 ? 3 : 0
                let minSeg: CGFloat = 6
                let usable = max(0, size.width - gap * CGFloat(count - 1))
                let extra = max(0, usable - minSeg * CGFloat(count))
                var x: CGFloat = 0
                for item in items {
                    let ratio = CGFloat(item.tokens) / CGFloat(total)
                    let width = minSeg + extra * ratio
                    let rect = CGRect(x: x, y: 0, width: min(width, max(0, size.width - x)), height: size.height)
                    context.fill(Path(roundedRect: rect, cornerRadius: size.height / 2), with: .color(item.color))
                    x += width + gap
                }
            }
            .frame(height: 6)
            .clipShape(Capsule())
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                ForEach(items, id: \.id) { item in
                    let pct = Int((Double(item.tokens) / Double(total) * 100).rounded())
                    HStack(spacing: 8) {
                        Circle()
                            .fill(item.color)
                            .frame(width: 6, height: 6)
                        Text(item.label)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.ink)
                        Spacer()
                        Text(hideAmounts ? "••%" : "\(pct)%")
                            .font(BoardFont.sans(12))
                            .monospacedDigit()
                            .foregroundStyle(ClaudePalette.placeholderInk)
                        Text(hideAmounts ? "••••" : UsageFormat.tokens(item.tokens))
                            .font(BoardFont.sans(13, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(minWidth: 52, alignment: .trailing)
                    }
                }
            }
        }
    }
}

struct MiniBarChart: View {
    let values: [Double]
    var highlighted = false

    var body: some View {
        Canvas { context, size in
            let count = values.count
            guard count > 0 else { return }
            let spacing: CGFloat = highlighted ? 3 : 6
            let barWidth = max(1, (size.width - spacing * CGFloat(count - 1)) / CGFloat(count))
            let hasActivity = values.contains { $0 > 0 }
            let emptyStyle = GraphicsContext.Shading.color(ClaudePalette.composerPlusFill)
            let mutedStyle = GraphicsContext.Shading.color(BoardTheme.accent.opacity(0.28))
            let strongStyle = GraphicsContext.Shading.color(BoardTheme.accent.opacity(0.85))
            let activeThreshold = count - 5

            for (index, value) in values.enumerated() {
                let height = hasActivity ? max(3, size.height * value) : 3
                let x = CGFloat(index) * (barWidth + spacing)
                let rect = CGRect(x: x, y: size.height - height, width: barWidth, height: height)
                let path = Path(roundedRect: rect, cornerRadius: 2)
                let shading = !hasActivity ? emptyStyle : ((highlighted && index < activeThreshold) ? mutedStyle : strongStyle)
                context.fill(path, with: shading)
            }
        }
        .accessibilityHidden(true)
    }
}

struct ProviderCard: View {
    let account: ProviderAccount
    var showsChevron = true
    @AppStorage(BoardPreference.hideAmounts, store: SharedStorage.preferences) private var hideAmounts = false
    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack(spacing: 11) {
                ProviderIcon(id: account.id, symbol: account.symbol, color: account.id == "claude" ? BoardTheme.accent : ClaudePalette.ink)
                Text(account.displayName).font(BoardType.cardTitle).foregroundStyle(ClaudePalette.ink)
                if let plan = account.displayPlan {
                    PlanBadge(title: plan)
                }
                Spacer()
                if showsChevron {
                    ClaudeGlyph.chevron.sized(13).foregroundStyle(ClaudePalette.placeholderInk)
                }
            }
            if account.visibleWindows.isEmpty {
                QuotaStatusPlaceholderRow(account: account)
            } else {
                ForEach(account.visibleWindows) { window in QuotaRow(window: window, providerID: account.id) }
            }
            if account.id == "kiro" {
                ClaudeDivider()
                HStack {
                    Text("套餐剩余积分").foregroundStyle(ClaudePalette.secondaryInk)
                    Spacer()
                    Text(hideAmounts ? "••••" : account.creditRemaining.map { $0.formatted(.number.precision(.fractionLength(0...2))) } ?? "暂不可用")
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.ink)
                }.font(BoardFont.sans(12))
            }
        }.claudeCard(padded: true).foregroundStyle(ClaudePalette.ink)
    }
}

struct QuotaRow: View {
    let window: QuotaWindow
    let providerID: String
    private let showUsedQuota = true
    var body: some View {
        let label = window.displayTitle(for: providerID)
        let fraction = QuotaDisplay.fraction(remaining: window.remaining, showUsed: showUsedQuota)
        let barColor = BoardTheme.quotaColor(remaining: window.remaining)
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer()
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(window.resetText(at: context.date))
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                }
                Text(QuotaDisplay.percentage(remaining: window.remaining, showUsed: showUsedQuota).map { "\($0)%" } ?? "—")
                    .font(BoardFont.sans(15, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(barColor)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            if let fraction {
                ClaudeProgressBar(fraction: fraction, tint: barColor, height: 6)
            }
        }.accessibilityElement(children: .ignore)
            .accessibilityLabel(quotaAccessibilityLabel)
    }

    private var quotaAccessibilityLabel: String {
        let label = window.displayTitle(for: providerID)
        let descriptor = showUsedQuota ? "已用" : "剩余"
        guard let percentage = QuotaDisplay.percentage(remaining: window.remaining, showUsed: showUsedQuota) else {
            return "\(label)，额度暂不可用"
        }
        return "\(label)，\(descriptor)百分之\(percentage)，\(window.resetText(at: .now))"
    }
}

struct BalanceCard: View {
    let account: BalanceAccount
    let hideAmounts: Bool
    var showsTotal = false
    var inlineAmount = false
    var showsChevron: Bool? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: inlineAmount ? 19 : 15) {
            header
            if inlineAmount {
                VStack(alignment: .leading, spacing: 7) {
                    captionRow
                    meter
                    totalRow
                }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(hideAmounts ? "••••" : account.formattedValue)
                        .font(BoardTheme.number(28))
                        .tracking(0.25)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(ClaudePalette.ink)
                    Text(account.unit)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                captionRow
                meter
                totalRow
            }
        }.frame(maxWidth: .infinity, minHeight: inlineAmount ? 0 : showsTotal ? 135 : 110,
                alignment: .topLeading).claudeCard(padded: true).foregroundStyle(ClaudePalette.ink)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: inlineAmount ? 11 : 6) {
            ProviderIcon(id: account.id, symbol: account.symbol, color: ClaudePalette.ink, size: inlineAmount ? 42 : 24)
            Text(account.name)
                .font(inlineAmount ? BoardType.cardTitle : BoardFont.sans(13, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if showsChevron ?? !showsTotal {
                ClaudeGlyph.chevron.sized(inlineAmount ? 13 : 11)
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .frame(height: inlineAmount ? 42 : nil, alignment: .center)
            }
        }
    }

    private var captionRow: some View {
        HStack(alignment: inlineAmount ? .firstTextBaseline : .bottom) {
            Text(account.caption).font(BoardFont.sans(inlineAmount ? 13 : 12)).foregroundStyle(ClaudePalette.secondaryInk)
            Spacer(minLength: 0)
            if inlineAmount {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(hideAmounts ? "••••" : account.formattedValue)
                        .font(BoardFont.font(19, weight: .medium)).monospacedDigit()
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Text(account.unit).font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
                }
            } else if showsTotal, account.unit != "%", let remaining = account.remainingFraction,
                      let percent = QuotaDisplay.percentage(remaining: remaining, showUsed: false) {
                Text(hideAmounts ? "•••" : "\(percent)%")
                    .font(BoardFont.sans(12, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
        }
    }

    @ViewBuilder private var meter: some View {
        if showsTotal, let remaining = account.remainingFraction {
            let value = hideAmounts ? 0 : remaining
            ClaudeProgressBar(
                fraction: value,
                tint: hideAmounts ? ClaudePalette.placeholderInk : BoardTheme.quotaColor(remaining: remaining),
                height: 5
            )
        }
    }

    @ViewBuilder private var totalRow: some View {
        if showsTotal, account.remainingFraction != nil, let total = account.totalAmount {
            HStack {
                Text("总量").foregroundStyle(ClaudePalette.secondaryInk)
                Spacer()
                Text(hideAmounts ? "••••" : "\(UsageFormat.amount(total)) \(account.unit)")
                    .foregroundStyle(ClaudePalette.ink)
                    .monospacedDigit()
            }.font(BoardFont.sans(12))
        }
    }
}

struct BalanceDetailView: View {
    let store: DashboardStore
    let account: BalanceAccount
    @AppStorage(BoardPreference.hideAmounts, store: SharedStorage.preferences) private var hideAmounts = false
    @Environment(\.dismiss) private var dismiss
    private var currentAccount: BalanceAccount {
        store.snapshot?.balances.first(where: { $0.id == account.id }) ?? account
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if store.snapshot?.isDemo == true { DemoNotice() }
                BalanceCard(account: currentAccount, hideAmounts: hideAmounts, showsTotal: true)
                ClaudeSectionHeader(title: "详情", leading: 4, top: 2, bottom: 0)
                ProviderDetailsCard(name: currentAccount.name, plan: currentAccount.plan,
                                    observedAt: currentAccount.observedAt, expiresAt: currentAccount.expiresAt)
                UsageUpdatedFooter(store: store)
            }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 28)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: account.name, leading: .back { dismiss() }, showsBlurBackdrop: true) {
                EmptyView()
            }
        }
        .boardBackground()
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .navigationBarBackButtonHidden(true)
        .toolbar(.hidden, for: .navigationBar)
        .refreshable { await store.refresh() }
    }
}

struct ProviderDetailsCard: View {
    let name: String
    let plan: String?
    let observedAt: Date?
    var expiresAt: Date? = nil
    var resetCredits: Int? = nil
    var showsResetCredits = false

    var body: some View {
        VStack(spacing: 13) {
            row("名称", name)
            if let plan, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ClaudeDivider()
                row("套餐", plan)
            }
            if showsResetCredits {
                ClaudeDivider()
                row("重置次数", resetCredits.map(String.init) ?? "暂不可用")
            }
            if let expiresAt {
                ClaudeDivider()
                row("到期时间", expiresAt.formatted(date: .abbreviated, time: .shortened))
            }
            ClaudeDivider()
            row("更新时间", observedAt?.formatted(date: .abbreviated, time: .shortened) ?? "暂不可用")
        }.claudeCard(padded: true)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(label).foregroundStyle(ClaudePalette.secondaryInk)
            Spacer(minLength: 0)
            Text(value).foregroundStyle(ClaudePalette.ink).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(BoardType.body)
    }
}


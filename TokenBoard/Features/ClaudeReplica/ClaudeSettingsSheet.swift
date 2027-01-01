import SwiftUI
import UIKit
import WidgetKit

enum ClaudeSettingsRoute: Hashable {
    case profile
    case notifications
    case privacy
    case features
    case connectors
    case chatChannel
    case dockTabs
    case storage
}

/// Chat 设置页面（个人资料、账单/TokenBoard、通知、隐私、在线检测与外观）。
struct ClaudeSettingsSheet: View {
    @Bindable var store: ClaudeChatStore
    let dashboardStore: DashboardStore
    let quotaReminders: QuotaReminderService
    var codeStore: CodeStore? = nil
    var initialRoute: ClaudeSettingsRoute? = nil
    var onConnectionSaved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ClaudeHaptics.preferenceKey) private var hapticsEnabled = true
    @AppStorage(BoardPreference.appearance, store: SharedStorage.preferences) private var appearance = AppAppearance.system.rawValue
    @AppStorage(ClaudeLinkOpenMode.preferenceKey) private var linkOpenModeRaw = ClaudeLinkOpenMode.defaultBrowser.rawValue
    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var conversationFontSizeRaw = ClaudeConversationFontSize.standard.rawValue

    @State private var showAboutAlert = false
    @State private var navPath: [ClaudeSettingsRoute] = []

    private var linkOpenMode: ClaudeLinkOpenMode {
        ClaudeLinkOpenMode(rawValue: linkOpenModeRaw) ?? .defaultBrowser
    }

    private var conversationFontSizeBinding: Binding<ClaudeConversationFontSize> {
        Binding(
            get: { ClaudeConversationFontSize.resolved(from: conversationFontSizeRaw) },
            set: { conversationFontSizeRaw = $0.rawValue }
        )
    }

    var body: some View {
        NavigationStack(path: $navPath) {
            settingsContent
                .navigationDestination(for: ClaudeSettingsRoute.self) { route in
                    switch route {
                    case .profile:
                        ClaudePersonalProfilePage(store: store) {
                            if !navPath.isEmpty { navPath.removeLast() }
                        }
                    case .notifications:
                        ClaudeNotificationsPage(store: dashboardStore, quotaReminders: quotaReminders)
                    case .privacy:
                        ClaudePrivacyPage(store: store)
                    case .features:
                        ClaudeFeaturesPage(store: store, codeStore: codeStore)
                    case .connectors:
                        ClaudeConnectorsPage(store: store, dashboardStore: dashboardStore, codeStore: codeStore,
                                             prioritizeRoutes: initialRoute == .connectors,
                                             onConnectionSaved: onConnectionSaved)
                    case .chatChannel:
                        ClaudeChatChannelPage(store: store, dashboardStore: dashboardStore)
                    case .dockTabs:
                        ClaudeDockTabsPage()
                    case .storage:
                        ClaudeStoragePage()
                    }
                }
        }
        .presentationBackground(ClaudePalette.groupedBackground)
        .onAppear {
            if let initialRoute, navPath.isEmpty { navPath = [initialRoute] }
        }
        #if DEBUG
        .task {
            let args = ProcessInfo.processInfo.arguments
            let targetRoute: ClaudeSettingsRoute?
            if args.contains("--claude-profile") || args.contains("--claude-profile-dirty") {
                targetRoute = .profile
            } else if args.contains("--claude-notifications") {
                targetRoute = .notifications
            } else if args.contains("--claude-privacy") {
                targetRoute = .privacy
            } else if args.contains("--claude-features") {
                targetRoute = .features
            } else if args.contains("--claude-connectors") {
                targetRoute = .connectors
            } else if args.contains("--claude-chat-channel-demo") || args.contains("--claude-chat-channel-direct-demo") {
                targetRoute = .chatChannel
            } else if args.contains("--claude-dock-tabs") {
                targetRoute = .dockTabs
            } else {
                targetRoute = nil
            }
            if let targetRoute {
                try? await Task.sleep(for: .milliseconds(750))
                if navPath.isEmpty {
                    navPath = [targetRoute]
                }
            }
        }
        #endif
    }

    private var settingsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                identityCard

                ClaudeSettingsLayout.header("账户")
                accountCard
                if store.healthStatus?.ok != true, let reason = store.healthError, !reason.isEmpty {
                    Text(reason)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                }

                ClaudeSettingsLayout.header("应用")
                appCard
                Text(
                    linkOpenMode == .inAppBrowser
                        ? "已开启「应用内浏览器」，回复中的参考链接将在应用内打开。"
                        : "无需询问即打开的链接（例如回复中的参考链接）会在系统浏览器中打开。"
                )
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)

                ClaudeSettingsLayout.header("外观")
                appearanceCard
                fontSizeCard
                    .padding(.top, 12)
                Text("全局调整应用字号（默认正文 16pt，小号 15pt），标题与辅助文字同步按比例缩放。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }
            .padding(.horizontal, ClaudeSettingsLayout.margin)
            .padding(.top, 10)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .appTitledHeader("设置", leadingLabel: "关闭设置") {
            AppHeaderCircleButton(glyph: .info, label: "关于") { showAboutAlert = true }
        }
        .onChange(of: hapticsEnabled) { _, enabled in
            if enabled { ClaudeHaptics.impact() }
        }
        .task {
            await store.checkHealth(force: false, silent: store.healthStatus != nil)
        }
        .alert("关于", isPresented: $showAboutAlert) {
            Button("确定", role: .cancel) {}
        } message: {
            let fallbackModel = store.isDirectMode ? DirectChatSettings.model : "未连接"
            Text("TokenBoard · 原生移动工作台\nChat 通道：\(store.channelMode.title)\n当前模型：\(store.healthStatus?.model ?? fallbackModel)")
        }
    }

    // MARK: - Cards

    private var identityCard: some View {
        Button {
            navPath.append(.profile)
        } label: {
            HStack(spacing: 8) {
                ClaudeProfileAvatar(size: 38, profile: store.personalProfile)
                VStack(alignment: .leading, spacing: 2) {
                    let primaryName = store.personalProfile.fullName.isEmpty ? "个人" : store.personalProfile.fullName
                    Text(primaryName)
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    if !store.personalProfile.nickname.isEmpty && store.personalProfile.nickname != primaryName {
                        Text(store.personalProfile.nickname)
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                Spacer()
            }
            .padding(.leading, 20)
            .padding(.trailing, 16)
            .frame(minHeight: 72)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClaudeSettingsRowButtonStyle())
        .claudeCard()
    }

    private var accountCard: some View {
        VStack(spacing: 0) {
            Button {
                navPath.append(.profile)
            } label: {
                rowContent(icon: ClaudeGlyph.profile.image, title: "个人资料") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            Button {
                navPath.append(.notifications)
            } label: {
                rowContent(icon: ClaudeGlyph.notifications.image, title: "通知") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            Button {
                navPath.append(.privacy)
            } label: {
                rowContent(icon: ClaudeGlyph.privacy.image, title: "隐私") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
        }
        .claudeCard()
    }

    private var appCard: some View {
        VStack(spacing: 0) {
            Button {
                navPath.append(.features)
            } label: {
                rowContent(icon: ClaudeGlyph.sliders.image, title: "功能") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            Button {
                navPath.append(.connectors)
            } label: {
                rowContent(icon: ClaudeGlyph.link.image, title: "连接") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            rowContent(icon: ClaudeGlyph.globe.image, title: "链接打开方式") {
                Menu {
                    ForEach(ClaudeLinkOpenMode.allCases) { option in
                        Button {
                            ClaudeHaptics.impact()
                            linkOpenModeRaw = option.rawValue
                        } label: {
                            if linkOpenMode == option {
                                Label(option.rawValue, image: "ClaudeIconCheck")
                            } else {
                                Text(option.rawValue)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(linkOpenMode.rawValue)
                            .font(BoardFont.sans(15.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        ClaudeGlyph.upDown.sized(14)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
            }
            rowDivider
            Button {
                navPath.append(.dockTabs)
            } label: {
                rowContent(icon: ClaudeGlyph.grid.image, title: "底部标签栏") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            Button {
                navPath.append(.storage)
            } label: {
                rowContent(icon: Image(systemName: "internaldrive"), title: "存储") { chevron }
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
            rowDivider
            rowContent(icon: ClaudeGlyph.haptics.image, title: "触感反馈") {
                Toggle("触感反馈", isOn: $hapticsEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(BoardTheme.accent)
                    .accessibilityIdentifier("chat.settings.haptics")
            }
        }
        .claudeCard()
    }

    private var appearanceCard: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach([AppAppearance.light, .dark, .system]) { option in
                let selected = appearance == option.rawValue
                Button {
                    appearance = option.rawValue
                    ClaudeHaptics.impact()
                } label: {
                    VStack(spacing: 8) {
                        ClaudeAppearancePreview(option: option, selected: selected)
                        Text(option.rawValue)
                            .font(BoardFont.sans(12, weight: selected ? .medium : .regular))
                            .foregroundStyle(selected ? BoardTheme.accent : ClaudePalette.ink)
                    }
                }
                .buttonStyle(ClaudePressButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .claudeCard()
    }

    private var fontSizeCard: some View {
        HStack(spacing: 12) {
            Text("字体大小")
                .font(BoardFont.sans(16))
                .foregroundStyle(ClaudePalette.ink)
            Spacer(minLength: 8)
            ClaudeSegmentedPicker(
                options: ClaudeConversationFontSize.allCases,
                selection: conversationFontSizeBinding,
                compact: true,
                identifier: "settings.conversationFontSize"
            ) { $0.title }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 54)
        .claudeCard()
    }

    // MARK: - Rows

    private func rowContent<Trailing: View>(
        icon: Image,
        title: String,
        tint: Color? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        ClaudeSettingsRowContent(icon: icon, title: title, tint: tint, trailing: trailing)
    }

    private var chevron: some View {
        ClaudeSettingsChevron()
    }

    private var rowDivider: some View {
        ClaudeSettingsLayout.divider
    }

    @ViewBuilder
    private var healthBadge: some View {
        if store.isReconnecting || (store.healthCheckInFlight && store.healthStatus == nil) {
            ProgressView()
                .controlSize(.small)
        } else if let status = store.healthStatus, status.ok {
            HStack(spacing: 5) {
                Circle()
                    .fill(ClaudePalette.statusGreen)
                    .frame(width: 7, height: 7)
                Text("在线")
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(ClaudePalette.statusGreen)
            }
        } else {
            HStack(spacing: 5) {
                Circle()
                    .fill(store.isConfigured ? ClaudePalette.destructive : ClaudePalette.secondaryInk)
                    .frame(width: 7, height: 7)
                Text(store.isConfigured ? "离线" : "未连接")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
        }
    }
}

private struct ClaudeAppearancePreview: View {
    let option: AppAppearance
    let selected: Bool

    var body: some View {
        Canvas { context, size in
            draw(in: context, size: size, dark: option == .dark)
            if option == .system {
                var context = context
                let diagonal = Path { path in
                    path.move(to: CGPoint(x: size.width, y: 0))
                    path.addLine(to: CGPoint(x: size.width, y: size.height))
                    path.addLine(to: CGPoint(x: 0, y: size.height))
                    path.closeSubpath()
                }
                context.clip(to: diagonal)
                draw(in: context, size: size, dark: true)
            }
        }
        .frame(height: 72)
        .clipShape(.rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(selected ? BoardTheme.accent : ClaudePalette.separator, lineWidth: selected ? 2 : 0.5)
        }
        .accessibilityHidden(true)
    }

    private func draw(in context: GraphicsContext, size: CGSize, dark: Bool) {
        let bounds = CGRect(origin: .zero, size: size)
        context.fill(Path(bounds), with: .color(dark ? Color(white: 0.09) : Color(white: 0.97)))
        let card = Path(roundedRect: bounds.insetBy(dx: 8, dy: 8), cornerRadius: 9)
        context.fill(card, with: .color(dark ? Color(white: 0.13) : .white))
        context.stroke(card, with: .color(Color.gray.opacity(0.36)), lineWidth: 0.5)
        let lineColor = Color(white: dark ? 0.62 : 0.47)
        for (index, fraction) in [0.38, 0.27].enumerated() {
            let rect = CGRect(x: 16, y: 16 + CGFloat(index) * 7, width: size.width * fraction, height: 3)
            context.fill(Path(roundedRect: rect, cornerRadius: 1.5), with: .color(lineColor))
        }
        let dot = CGRect(x: size.width - 28, y: size.height - 28, width: 12, height: 12)
        context.fill(Path(ellipseIn: dot), with: .color(BoardTheme.accent))
    }
}

struct ClaudeNotificationsPage: View {
    let store: DashboardStore
    let quotaReminders: QuotaReminderService
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 14) {
                        Text("额度重置提醒")
                            .font(BoardFont.sans(16))
                            .foregroundStyle(ClaudePalette.ink)
                        Spacer()
                        Toggle("额度重置提醒", isOn: Binding(
                            get: { quotaReminders.isEnabled },
                            set: { enabled in
                                Task {
                                    await quotaReminders.setEnabled(
                                        enabled,
                                        snapshot: store.errorMessage == nil ? store.snapshot : nil
                                    )
                                }
                            }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(BoardTheme.accent)
                        .disabled(quotaReminders.isBusy)
                        .accessibilityIdentifier("settings.quotaReminders")
                    }
                    .padding(.horizontal, 20)
                    .frame(minHeight: 54)
                }
                .claudeCard()

                Text(quotaReminders.message ?? "在订阅额度即将重置时发送本地通知提醒。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 9)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("通知", leadingLabel: "返回设置", leadingGlyph: .back)
    }
}

struct ClaudePrivacyPage: View {
    @Bindable var store: ClaudeChatStore
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var syncFeedback: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(spacing: 0) {
                    ClaudeSettingsRowContent(icon: ClaudeGlyph.drive.image, title: "本地缓存") {
                        Text("\(store.sessions.count) 个会话 · \(store.cachedMessageCount) 条消息")
                            .font(BoardFont.sans(15))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }
                    ClaudeDivider(leading: 58, trailing: 20)
                    Button {
                        Task {
                            await store.refreshSessions(silent: false)
                            syncFeedback = store.errorBanner == nil ? "已同步最新会话" : "同步失败"
                        }
                    } label: {
                        ClaudeSettingsRowContent(icon: ClaudeGlyph.sync.image, title: "同步历史") {
                            if store.isLoadingSessions {
                                ProgressView().controlSize(.small)
                            } else if let syncFeedback {
                                Text(syncFeedback)
                                    .font(BoardFont.sans(14))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            } else {
                                ClaudeSettingsChevron()
                            }
                        }
                    }
                    .buttonStyle(ClaudeSettingsRowButtonStyle())
                    .disabled(store.isDirectMode || !store.isConfigured || store.isLoadingSessions)
                }
                .claudeCard()

                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    ClaudeSettingsRowContent(icon: ClaudeGlyph.trash.image, title: "清空全部历史记录", tint: ClaudePalette.destructive) {}
                }
                .buttonStyle(ClaudeSettingsRowButtonStyle())
                .claudeCard()
                .padding(.top, 16)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("隐私", leadingLabel: "返回设置", leadingGlyph: .back)
        .confirmationDialog(
            "确认清空全部历史记录？",
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button("清空全部历史记录", role: .destructive) {
                Task {
                    let ok = await store.clearAllHistory()
                    syncFeedback = ok ? "已清空全部会话" : "清空失败"
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(store.isDirectMode ? "将清除本地缓存中的全部历史会话，此操作不可撤销。" : "将同时清除本地缓存与 Mac 网关持久化会话，此操作不可撤销。")
        }
    }
}

struct ClaudeFeaturesPage: View {
    @Bindable var store: ClaudeChatStore
    var codeStore: CodeStore? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ClaudeFeaturePreference.startPageKey) private var startPageRaw = ClaudeStartPage.chat.rawValue
    @AppStorage(ClaudeDockTab.orderPreferenceKey) private var dockTabOrderRaw = ClaudeDockTab.defaultOrderRaw
    @AppStorage(ClaudeDockTab.hiddenPreferenceKey) private var dockHiddenTabsRaw = ""
    @AppStorage(ClaudeFeaturePreference.webSearchKey) private var webSearchEnabled = true
    @AppStorage(ClaudeFeaturePreference.autoScrollKey) private var autoScrollEnabled = true
    @AppStorage(ClaudeFeaturePreference.codeAutoHealthKey) private var codeAutoHealth = true
    @AppStorage(ClaudeFeaturePreference.codeVoiceDictationKey) private var codeVoiceDictation = false
    @AppStorage(ClaudeFeaturePreference.toolAccessModeKey) private var toolAccessModeRaw = ClaudeToolAccessMode.auto.rawValue

    private var startPage: ClaudeStartPage {
        ClaudeStartPage(rawValue: startPageRaw) ?? .chat
    }

    private var availableStartPages: [ClaudeStartPage] {
        let visible = Set(ClaudeDockTab.visibleTabs(orderRaw: dockTabOrderRaw, hiddenRaw: dockHiddenTabsRaw))
        return ClaudeStartPage.allCases.filter { option in
            option == .lastUsed || option == startPage || option.dockTab.map { visible.contains($0) } == true
        }
    }

    private var toolAccessMode: ClaudeToolAccessMode {
        ClaudeToolAccessMode(rawValue: toolAccessModeRaw) ?? .auto
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 14) {
                    Text("起始页面")
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer(minLength: 10)
                    Menu {
                        ForEach(availableStartPages) { option in
                            Button {
                                ClaudeHaptics.impact()
                                startPageRaw = option.rawValue
                            } label: {
                                if startPage == option {
                                    Label(option.title, image: "ClaudeIconCheck")
                                } else {
                                    Text(option.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(startPage.title)
                                .font(BoardFont.sans(15.5))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            ClaudeGlyph.upDown.sized(14)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .menuOrder(.fixed)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 54)
                .claudeCard()

                Text("选择打开 TokenBoard 时的起始页面。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 18)

                VStack(spacing: 0) {
                    featureToggleRow(
                        icon: ClaudeGlyph.globe.image,
                        title: "联网搜索",
                        badge: store.isDirectMode ? "原生 / 通用" : "AnySearch",
                        subtitle: store.isDirectMode
                            ? "开启后优先调用厂商原生联网搜索（OpenAI / Anthropic / Gemini / OpenRouter），其他中转自动使用通用检索兜底。"
                            : "允许对话在需要实时信息时通过 Mac 网关 AnySearch 检索网页并返回来源。",
                        isOn: $webSearchEnabled
                    )
                    ClaudeDivider(leading: 58, trailing: 20)
                    featureToggleRow(
                        icon: ClaudeGlyph.down.image,
                        title: "自动滚动至最新回复",
                        subtitle: "流式生成回答时自动保持在消息底部，手动上滑时暂停跟随。",
                        isOn: $autoScrollEnabled
                    )
                    ClaudeDivider(leading: 58, trailing: 20)
                    HStack(alignment: .top, spacing: 14) {
                        ClaudeGlyph.sliders.sized(ClaudeGlyph.Size.emphasis)
                            .foregroundStyle(ClaudePalette.mutedInk)
                            .frame(width: 24, height: 24)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("默认思考深度")
                                .font(BoardFont.sans(16))
                                .foregroundStyle(ClaudePalette.ink)
                            Text("新建对话时默认使用的模型思考档位。")
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 10)
                        Menu {
                            ForEach(ClaudeThinkingEffort.allCases) { level in
                                Button {
                                    ClaudeHaptics.impact()
                                    store.thinkingEffort = level
                                } label: {
                                    if store.thinkingEffort == level {
                                        Label(level.title, image: "ClaudeIconCheck")
                                    } else {
                                        Text(level.title)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(store.thinkingEffort.title)
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                ClaudeGlyph.upDown.sized(14)
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                            .padding(.vertical, 6)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
                .claudeCard()

                ClaudeSectionHeader(title: "Code", leading: 20, top: 24, bottom: 10)
                VStack(spacing: 0) {
                    featureToggleRow(
                        icon: ClaudeGlyph.code.image,
                        title: "自动检测设备状态",
                        subtitle: "进入 Code 页或下拉刷新时自动检测远端设备在线状态。",
                        isOn: $codeAutoHealth
                    )
                    ClaudeDivider(leading: 58, trailing: 20)
                    featureToggleRow(
                        icon: Image(systemName: "mic"),
                        title: "语音听写按钮",
                        subtitle: "在 Code 输入框右侧显示 iOS 原生语音听写按钮，关闭后隐藏。",
                        isOn: $codeVoiceDictation
                    )
                    if let codeStore {
                        ClaudeDivider(leading: 58, trailing: 20)
                        featureToggleRow(
                            icon: ClaudeGlyph.sparkles.image,
                            title: "建议下一条提示词",
                            subtitle: "对于支持的提供方，每轮回复完成后在空输入框上方预测下一条消息，轻点填入或直接发送。每次预测都会在你的套餐上产生一次额外的缓存请求，已打开的会话可能需要重启才能应用更改。",
                            isOn: Binding(
                                get: { codeStore.promptSuggestionsEnabled },
                                set: { enabled in Task { await codeStore.setPromptSuggestionsEnabled(enabled) } }
                            )
                        )
                    }
                }
                .claudeCard()

                if !store.isDirectMode {
                    ClaudeSectionHeader(title: "工具访问权限", leading: 20, top: 24, bottom: 10)
                    VStack(spacing: 0) {
                        ForEach(Array(ClaudeToolAccessMode.allCases.enumerated()), id: \.element.id) { index, mode in
                            Button {
                                ClaudeHaptics.impact()
                                toolAccessModeRaw = mode.rawValue
                            } label: {
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(mode.rawValue)
                                            .font(BoardFont.sans(16))
                                            .foregroundStyle(ClaudePalette.ink)
                                        Text(mode.subtitle)
                                            .font(BoardFont.sans(13))
                                            .foregroundStyle(ClaudePalette.secondaryInk)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    Spacer(minLength: 8)
                                    if toolAccessMode == mode {
                                        ClaudeGlyph.check.sized(13)
                                            .foregroundStyle(BoardTheme.accent)
                                    }
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 15)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(ClaudeSettingsRowButtonStyle())
                            if index + 1 < ClaudeToolAccessMode.allCases.count {
                                ClaudeDivider(leading: 20, trailing: 20)
                            }
                        }
                    }
                    .claudeCard()
                    .opacity(webSearchEnabled ? 1 : 0.52)
                    .disabled(!webSearchEnabled)
                    if !webSearchEnabled {
                        Text("开启上方「联网搜索」后生效。")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 20)
                            .padding(.top, 8)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("功能", leadingLabel: "返回设置", leadingGlyph: .back)
    }

    private func featureToggleRow(
        icon: Image,
        title: String,
        badge: String? = nil,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(alignment: .top, spacing: 14) {
            icon
                .resizable()
                .scaledToFit()
                .frame(width: ClaudeGlyph.Size.emphasis, height: ClaudeGlyph.Size.emphasis)
                .foregroundStyle(ClaudePalette.mutedInk)
                .frame(width: 24, height: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.ink)
                    if let badge {
                        Text(badge)
                            .font(BoardFont.sans(11.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(ClaudePalette.composerPlusFill))
                    }
                }
                Text(subtitle)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(BoardTheme.accent)
                .padding(.top, 2)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
    }
}

private struct ClaudeDockTabsPage: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ClaudeDockTab.orderPreferenceKey) private var orderRaw = ClaudeDockTab.defaultOrderRaw
    @AppStorage(ClaudeDockTab.hiddenPreferenceKey) private var hiddenRaw = ""
    @State private var order: [ClaudeDockTab] = []

    private var hiddenTabs: Set<ClaudeDockTab> {
        ClaudeDockTab.hiddenSet(raw: hiddenRaw)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("调整底部标签栏的显示与顺序，保存后立即生效。消息与用量固定显示。")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 14)

                VStack(spacing: 0) {
                    ForEach(Array(order.enumerated()), id: \.element) { index, tab in
                        row(tab: tab, index: index)
                        if index + 1 < order.count {
                            ClaudeDivider(leading: 20, trailing: 20)
                        }
                    }
                }
                .claudeCard()
                .padding(.horizontal, 20)
                .padding(.top, 14)
            }
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("底部标签栏", leadingLabel: "返回设置", leadingGlyph: .back)
        .onAppear {
            if order.isEmpty { order = ClaudeDockTab.ordered(raw: orderRaw) }
        }
    }

    private func row(tab: ClaudeDockTab, index: Int) -> some View {
        let isVisible = !hiddenTabs.contains(tab)
        return HStack(spacing: 12) {
            Image(tab.dockAssetName)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 22, height: 22)
                .foregroundStyle(isVisible ? ClaudePalette.mutedInk : ClaudePalette.placeholderInk.opacity(0.55))
            Text(tab.title)
                .font(BoardFont.sans(16))
                .foregroundStyle(isVisible ? ClaudePalette.ink : ClaudePalette.secondaryInk)
            Spacer(minLength: 8)
            if tab.canHide {
                Toggle("显示\(tab.title)", isOn: Binding(
                    get: { isVisible },
                    set: { setVisible($0, for: tab) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(BoardTheme.accent)
                .padding(.trailing, 4)
            } else {
                Text("固定")
                    .font(BoardFont.sans(12, weight: .medium))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(ClaudePalette.composerPlusFill))
                    .padding(.trailing, 4)
            }
            arrowButton(glyph: .up, enabled: index > 0) {
                move(index, by: -1)
            }
            .accessibilityLabel("上移\(tab.title)")
            arrowButton(glyph: .down, enabled: index + 1 < order.count) {
                move(index, by: 1)
            }
            .accessibilityLabel("下移\(tab.title)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func setVisible(_ visible: Bool, for tab: ClaudeDockTab) {
        guard tab.canHide else { return }
        ClaudeHaptics.impact()
        var next = hiddenTabs
        if visible {
            next.remove(tab)
        } else {
            next.insert(tab)
        }
        hiddenRaw = ClaudeDockTab.allCases.filter { next.contains($0) }.map(\.rawValue).joined(separator: ",")
    }

    private func arrowButton(glyph: ClaudeGlyph, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            glyph.sized(14)
                .foregroundStyle(enabled ? ClaudePalette.secondaryInk : ClaudePalette.placeholderInk.opacity(0.4))
                .frame(width: 34, height: 34)
                .background(Capsule().fill(ClaudePalette.composerPlusFill))
                .contentShape(Capsule())
        }
        .buttonStyle(ClaudePressButtonStyle())
        .disabled(!enabled)
    }

    private func move(_ index: Int, by offset: Int) {
        let target = index + offset
        guard order.indices.contains(index), order.indices.contains(target) else { return }
        ClaudeHaptics.impact()
        withAnimation(ClaudeMotion.snappy) {
            order.swapAt(index, target)
        }
        orderRaw = order.map(\.rawValue).joined(separator: ",")
    }
}

struct ClaudeConnectorsPage: View {
    @Bindable var store: ClaudeChatStore
    let dashboardStore: DashboardStore
    var codeStore: CodeStore? = nil
    var prioritizeRoutes = false
    var onConnectionSaved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss

    @State private var lanURL = ConnectionSettings.lanURLText
    @State private var lanHostURL = ConnectionSettings.lanHostURLText
    @State private var tailscaleURL = ConnectionSettings.tailscaleURLText
    @State private var tailscaleHostname = ConnectionSettings.tailscaleHostname
    @State private var tunnelURL = ConnectionSettings.tunnelURLText
    @State private var gatewayURL = ConnectionSettings.urlText
    @State private var gatewayToken = (try? ConnectionSettings.token()) ?? ""
    @AppStorage(ClaudeFeaturePreference.codeDeviceNameKey) private var codeDeviceName = "Mac mini"
    @AppStorage(BoardPreference.useLocalCodexGateway, store: SharedStorage.preferences) private var useLocalCodexGateway = false

    @State private var showsQRScanner = false
    @State private var showsLinkPairing = false
    @State private var showsAdvancedRoutes = false
    @State private var statusMessage: String?
    @State private var isTesting = false
    @Environment(\.colorScheme) private var colorScheme

    private let rowIconSize: CGFloat = 18

    private var canSaveAndTest: Bool {
        let hasAnyURL = ![lanURL, lanHostURL, tailscaleURL, tunnelURL, gatewayURL]
            .allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return hasAnyURL && !isTesting
    }

    private var configuredGatewayTags: [String] {
        var tags: [String] = []
        if !lanURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tags.append("局域网") }
        if !lanHostURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tags.append(".local") }
        if !tailscaleURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tags.append("Tailscale") }
        if !tunnelURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { tags.append("公网隧道") }
        if tags.isEmpty && !gatewayURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            tags.append(ConnectionSettings.routeLabel(for: gatewayURL))
        }
        return tags
    }

    private var gatewayRouteSummary: String {
        if configuredGatewayTags.isEmpty {
            return "未配置线路 · 点此手动填写"
        }
        return "已配置 \(configuredGatewayTags.joined(separator: " / "))"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if prioritizeRoutes {
                    gatewaySection(top: 14)
                    t3Section(top: 22)
                } else {
                    t3Section(top: 14)
                    gatewaySection(top: codeStore != nil ? 22 : 14)
                }
                localGatewaySection(top: 22)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("连接", leadingLabel: "返回设置", leadingGlyph: .back)
        .onAppear {
            if prioritizeRoutes || !ConnectionSettings.configured {
                showsAdvancedRoutes = true
            }
            Task { await probeLocalCodexGateway(force: false) }
        }
        .fullScreenCover(isPresented: $showsQRScanner) {
            CodeQRScannerSheet(
                onPaired: applyImportedPairing,
                onSwitchToLink: { showsLinkPairing = true }
            )
        }
        .sheet(isPresented: $showsLinkPairing) {
            CodeLinkPairingSheet(onPaired: applyImportedPairing)
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
    }

    @ViewBuilder
    private func t3Section(top: CGFloat) -> some View {
        if codeStore != nil {
            ClaudeSectionHeader(title: "T3 Code（编程会话）", leading: 20, top: top, bottom: 10)
            T3ConnectionCard {
                codeStore?.notifyConfigurationChanged()
                onConnectionSaved()
                Task { await dashboardStore.refresh() }
            }
        }
    }

    private func gatewaySection(top: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ClaudeSectionHeader(title: "Mac 守护服务（tbcode）", leading: 20, top: top, bottom: 10)
            pairingCard

            VStack(spacing: 0) {
                Button {
                    ClaudeHaptics.impact()
                    withAnimation(ClaudeMotion.snappy) {
                        showsAdvancedRoutes.toggle()
                    }
                } label: {
                    HStack(spacing: 12) {
                        ClaudeGlyph.sliders.sized(rowIconSize)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(width: 24, height: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("连接线路与令牌")
                                .font(BoardFont.sans(16, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Text(gatewayRouteSummary)
                                .font(BoardFont.sans(12.5))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 8)
                        ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .rotationEffect(.degrees(showsAdvancedRoutes ? 90 : 0))
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ClaudeSettingsRowButtonStyle())

                if showsAdvancedRoutes {
                    ClaudeDivider(leading: 20, trailing: 20)
                    routesAndTokenCardBody
                }
            }
            .claudeCard()
            .padding(.top, 12)

            if let statusMessage {
                Text(statusMessage)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }

            Text("用于远程唤醒 T3 及同步本机服务。终端运行 tbcode link 扫码即可一次配置全部线路，系统自动按局域网 → Tailscale → 隧道优选。")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 20)
                .padding(.top, 8)
        }
    }

    private func localGatewaySection(top: CGFloat) -> some View {
        let usageStore = T3UsageStore.shared
        let canToggle = usageStore.localCodexAvailable == true
        let isChecking = usageStore.isCheckingLocalCodex
        let subtitle: String = {
            if isChecking {
                return "正在检测 tbcode 本地网关…"
            }
            if canToggle {
                return useLocalCodexGateway
                    ? "已开启：Codex 额度走本地网关（已跳过 T3 同步）"
                    : "已检测到 Easy-Codex，可开启改走本地网关"
            }
            return usageStore.localCodexError ?? "暂不可用：tbcode 未读到 Easy-Codex 额度"
        }()

        return VStack(alignment: .leading, spacing: 0) {
            ClaudeSectionHeader(title: "本地网关读取", leading: 20, top: top, bottom: 10)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    ClaudeGlyph.sliders.sized(rowIconSize)
                        .foregroundStyle(canToggle ? BoardTheme.accent : ClaudePalette.placeholderInk)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Codex")
                            .font(BoardFont.sans(16, weight: .medium))
                            .foregroundStyle(canToggle ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                        Text(subtitle)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if isChecking {
                        ProgressView().controlSize(.small)
                    }
                    Toggle("", isOn: Binding(
                        get: { useLocalCodexGateway },
                        set: { newValue in
                            guard canToggle else { return }
                            ClaudeHaptics.impact()
                            useLocalCodexGateway = newValue
                            SharedStorage.preferences.set(newValue, forKey: BoardPreference.useLocalCodexGateway)
                            onConnectionSaved()
                            Task {
                                if newValue {
                                    await T3UsageStore.shared.refreshLocalCodexQuota(force: true)
                                }
                                await dashboardStore.refresh()
                                WidgetCenter.shared.reloadAllTimelines()
                            }
                        }
                    ))
                    .labelsHidden()
                    .tint(BoardTheme.accent)
                    .disabled(!canToggle)
                    .opacity(canToggle ? 1 : 0.45)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

                ClaudeDivider(leading: 20, trailing: 20)

                Button {
                    ClaudeHaptics.impact()
                    Task { await probeLocalCodexGateway(force: true) }
                } label: {
                    HStack(spacing: 6) {
                        if isChecking {
                            ProgressView().controlSize(.small)
                        }
                        Text(isChecking ? "正在检测本地网关…" : "重新检测本地网关")
                            .font(BoardFont.sans(15, weight: .medium))
                            .foregroundStyle(isChecking ? ClaudePalette.placeholderInk : BoardTheme.accent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ClaudeSettingsRowButtonStyle())
                .disabled(isChecking)
            }
            .claudeCard()

            Text("仅针对 Codex 生效。开启后，Codex 的订阅额度改经 tbcode 读取本机 Easy-Codex，不再同步 T3；其他 Provider 与编程会话不受影响。")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 20)
                .padding(.top, 8)
        }
    }

    private func probeLocalCodexGateway(force: Bool) async {
        _ = await T3UsageStore.shared.refreshLocalCodexQuota(force: force)
    }

    private var pairingCard: some View {
        VStack(spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                showsQRScanner = true
            } label: {
                HStack(spacing: 12) {
                    Image("CodeMenuQR").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: rowIconSize, height: rowIconSize)
                        .foregroundStyle(BoardTheme.accent)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("扫码配对 Mac")
                            .font(BoardFont.sans(16, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        Text("扫描终端 tbcode link 生成的二维码")
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    ClaudeSettingsChevron()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())

            ClaudeDivider(leading: 56, trailing: 20)

            Button {
                ClaudeHaptics.impact()
                showsLinkPairing = true
            } label: {
                HStack(spacing: 12) {
                    ClaudeGlyph.link.sized(rowIconSize)
                        .foregroundStyle(BoardTheme.accent)
                        .frame(width: 24, height: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("粘贴配对链接")
                            .font(BoardFont.sans(16, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        Text("导入配对链接或 JSON 配置")
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    Spacer(minLength: 8)
                    ClaudeSettingsChevron()
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .contentShape(Rectangle())
            }
            .buttonStyle(ClaudeSettingsRowButtonStyle())
        }
        .claudeCard()
    }

    private var routesAndTokenCardBody: some View {
        VStack(spacing: 0) {
            fieldRow(title: "局域网 IP", placeholder: "http://192.168.x.x:8766", text: $lanURL, secure: false)
            ClaudeDivider(leading: 20, trailing: 20)
            fieldRow(title: "局域网域名", placeholder: "http://mac.local:8766", text: $lanHostURL, secure: false)
            ClaudeDivider(leading: 20, trailing: 20)
            fieldRow(title: "Tailscale", placeholder: "https://mac.ts.net 或 http://100.x:8766", text: $tailscaleURL, secure: false)
            ClaudeDivider(leading: 20, trailing: 20)
            fieldRow(title: "公网隧道", placeholder: "https://your-domain.example.com", text: $tunnelURL, secure: false)
            ClaudeDivider(leading: 20, trailing: 20)
            fieldRow(title: "访问令牌", placeholder: "Bearer Token", text: $gatewayToken, secure: true)
            ClaudeDivider(leading: 20, trailing: 20)
            HStack {
                Button {
                    saveAndTest()
                } label: {
                    HStack(spacing: 6) {
                        if isTesting {
                            ProgressView().controlSize(.small)
                        }
                        Text(isTesting ? "正在保存并检测…" : "保存并测试连接")
                            .font(BoardFont.sans(16, weight: .medium))
                            .foregroundStyle(canSaveAndTest ? BoardTheme.accent : ClaudePalette.placeholderInk)
                    }
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ClaudeSettingsRowButtonStyle())
                .disabled(!canSaveAndTest)
            }
            .padding(.horizontal, 20)
        }
    }

    private func fieldRow(title: String, placeholder: String, text: Binding<String>, secure: Bool, keyboard: UIKeyboardType = .URL) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(BoardFont.sans(15.5))
                .foregroundStyle(ClaudePalette.ink)
                .frame(width: 82, alignment: .leading)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(keyboard)
                }
            }
            .font(BoardFont.sans(15))
            .foregroundStyle(ClaudePalette.ink)
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 52)
    }

    private func applyImportedPairing(_ payload: ConnectionPairingPayload) {
        lanURL = ConnectionSettings.lanURLText
        lanHostURL = ConnectionSettings.lanHostURLText
        tailscaleURL = ConnectionSettings.tailscaleURLText
        tailscaleHostname = ConnectionSettings.tailscaleHostname
        tunnelURL = ConnectionSettings.tunnelURLText
        gatewayURL = ConnectionSettings.urlText
        gatewayToken = (try? ConnectionSettings.token()) ?? ""
        if let device = payload.deviceName, !device.isEmpty {
            codeDeviceName = device
        }
        codeStore?.markConfigurationUpdated()
        onConnectionSaved()
        isTesting = true
        statusMessage = nil
        Task { await testConnections() }
    }

    private func saveAndTest() {
        isTesting = true
        statusMessage = nil
        do {
            try ConnectionSettings.saveRoutes(
                mode: .auto,
                primaryURL: gatewayURL,
                lanURL: lanURL,
                lanHostURL: lanHostURL,
                tailscaleURL: tailscaleURL,
                tunnelURL: tunnelURL,
                tailscaleHostname: tailscaleHostname,
                token: gatewayToken
            )
            gatewayURL = ConnectionSettings.urlText
            codeStore?.markConfigurationUpdated()
            onConnectionSaved()
        } catch {
            isTesting = false
            statusMessage = "保存失败：请确认至少填写一条合法的局域网 / Tailscale / 隧道地址及 32 位以上令牌。"
            return
        }
        Task { await testConnections() }
    }

    private func testConnections() async {
        await T3CodeBackend.shared.resetRoutePreference()
        async let chatTask: Void = store.checkHealth(force: true)
        async let usageTask: Void = dashboardStore.refresh()
        async let codeTask: Void = codeStore?.refreshAll() ?? ()
        async let codexLocalTask: Bool = T3UsageStore.shared.refreshLocalCodexQuota(force: true)
        _ = await (chatTask, usageTask, codeTask, codexLocalTask)

        isTesting = false
        let gatewayOK = store.healthStatus?.ok == true
        let codeOK = codeStore?.hostStatus?.ok == true
        let routeLabel = codeStore?.activeRouteLabel ?? "自动"

        if gatewayOK && codeOK {
            statusMessage = "连接成功 · 当前走「\(routeLabel)」"
        } else if gatewayOK {
            statusMessage = "Mac 守护服务在线；T3 状态：\(codeStore?.statusError ?? "未运行")"
        } else if codeOK {
            statusMessage = "T3 已连通（\(routeLabel)）；Mac 守护服务未响应，请检查 tbcode 是否运行"
        } else {
            statusMessage = "配置已保存，但暂未连通，请确认 Mac 上的 tbcode 正在运行"
        }
        if let warning = ConnectionSettings.sharedStoreWarning {
            statusMessage = (statusMessage.map { $0 + "；" } ?? "") + warning
        }
    }
}

struct ClaudeChatChannelPage: View {
    @Bindable var store: ClaudeChatStore
    let dashboardStore: DashboardStore
    @Environment(\.dismiss) private var dismiss

    @State private var channelMode: ChatChannelMode
    @State private var presetID: String
    @State private var providerProtocol: DirectChatProviderProtocol
    @State private var baseURL: String
    @State private var model: String
    @State private var apiKey: String
    @State private var webSearchMode: DirectWebSearchMode
    @State private var tavilyKey: String
    @State private var isTesting = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    init(store: ClaudeChatStore, dashboardStore: DashboardStore) {
        self.store = store
        self.dashboardStore = dashboardStore
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--claude-chat-channel-direct-demo") {
            _channelMode = State(initialValue: .direct)
            _presetID = State(initialValue: "openai")
            _providerProtocol = State(initialValue: .openAICompatible)
            _baseURL = State(initialValue: "https://api.openai.com/v1")
            _model = State(initialValue: "gpt-4o")
            _apiKey = State(initialValue: "sk-demo-preview-only")
            _webSearchMode = State(initialValue: .auto)
            _tavilyKey = State(initialValue: "")
            _statusMessage = State(initialValue: "连接成功 · 模型 gpt-4o · 原生联网搜索已就绪")
            _statusIsError = State(initialValue: false)
            return
        }
        #endif
        let cfg = DirectChatSettings.currentConfig
        _channelMode = State(initialValue: DirectChatSettings.channelMode)
        _presetID = State(initialValue: DirectChatSettings.presetID)
        _providerProtocol = State(initialValue: cfg.providerProtocol)
        _baseURL = State(initialValue: cfg.baseURL)
        _model = State(initialValue: cfg.model)
        _apiKey = State(initialValue: cfg.apiKey)
        _webSearchMode = State(initialValue: cfg.webSearchMode)
        _tavilyKey = State(initialValue: cfg.tavilyKey)
    }

    private var selectedPreset: DirectChatPreset {
        DirectChatPreset.matching(id: presetID)
    }

    private var supportsNativeSearch: Bool {
        DirectChatURLHelper.supportsNativeWebSearch(protocol: providerProtocol, baseURL: baseURL)
    }

    private var canApplyDirect: Bool {
        !DirectChatURLHelper.normalizedBaseURL(baseURL).isEmpty
            && !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isTesting
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ClaudeSectionHeader(title: "对话模式", leading: 20, top: 14, bottom: 10)
                VStack(alignment: .leading, spacing: 12) {
                    ClaudeSegmentedPicker(
                        options: ChatChannelMode.allCases,
                        selection: $channelMode,
                        compact: false,
                        identifier: "chat.channel.mode"
                    ) { $0.title }
                    Text(
                        channelMode == .direct
                            ? "直连 API：无需连接 Mac 电脑，由 iPhone 直接请求模型接口并将历史会话保存在本机（受系统文件保护）；支持各大厂官方原生联网搜索及通用检索兜底。"
                            : "Mac 网关：复用「设置 → 连接」中的三路地址与 Mac 守护通信，共享本地 `pi` CLI 模型、AnySearch 联网检索与 SQLite 会话历史。"
                    )
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .claudeCard()

                if channelMode == .direct {
                    directModeSections
                } else {
                    gatewayModeSections
                }

                if let statusMessage {
                    Text(statusMessage)
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(statusIsError ? ClaudePalette.destructive : ClaudePalette.statusGreen)
                        .padding(.horizontal, 20)
                        .padding(.top, 10)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("Chat 通道", leadingLabel: "返回设置", leadingGlyph: .back)
    }

    private var directModeSections: some View {
        VStack(alignment: .leading, spacing: 0) {
            ClaudeSectionHeader(title: "服务预设", leading: 20, top: 22, bottom: 10)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(DirectChatPreset.all) { preset in
                    let active = presetID == preset.id
                    Button {
                        ClaudeHaptics.impact()
                        applyPreset(preset)
                    } label: {
                        Text(preset.title)
                            .font(BoardFont.sans(13.5, weight: active ? .semibold : .regular))
                            .foregroundStyle(active ? ClaudePalette.ink : ClaudePalette.secondaryInk)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(maxWidth: .infinity)
                            .frame(height: 36)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(active ? ClaudePalette.surface : ClaudePalette.composerPlusFill)
                            )
                            .overlay(
                                Capsule(style: .continuous)
                                    .strokeBorder(active ? ClaudePalette.ink.opacity(0.28) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(ClaudePressButtonStyle())
                }
            }

            ClaudeSectionHeader(title: "接口与密钥", leading: 20, top: 22, bottom: 10)
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Text("接口协议")
                        .font(BoardFont.sans(15.5))
                        .foregroundStyle(ClaudePalette.ink)
                        .frame(width: 78, alignment: .leading)
                    Spacer(minLength: 4)
                    Menu {
                        ForEach(DirectChatProviderProtocol.allCases) { proto in
                            Button {
                                ClaudeHaptics.impact()
                                providerProtocol = proto
                            } label: {
                                if providerProtocol == proto {
                                    Label(proto.title, image: "ClaudeIconCheck")
                                } else {
                                    Text(proto.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(providerProtocol.title)
                                .font(BoardFont.sans(15))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            ClaudeGlyph.upDown.sized(14)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .padding(.vertical, 6)
                    }
                    .menuOrder(.fixed)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 52)

                ClaudeDivider(leading: 20, trailing: 20)
                channelFieldRow(title: "Base URL", placeholder: "https://api.openai.com/v1", text: $baseURL, secure: false, keyboard: .URL)
                ClaudeDivider(leading: 20, trailing: 20)
                channelFieldRow(title: "模型 ID", placeholder: "gpt-4o / deepseek-chat", text: $model, secure: false, keyboard: .asciiCapable)
                ClaudeDivider(leading: 20, trailing: 20)
                channelFieldRow(title: "API Key", placeholder: "sk-...（存系统钥匙串）", text: $apiKey, secure: true, keyboard: .asciiCapable)
                ClaudeDivider(leading: 20, trailing: 20)
                HStack {
                    Button {
                        saveAndTestDirect()
                    } label: {
                        HStack(spacing: 6) {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            }
                            Text(isTesting ? "正在保存并检测…" : "保存并测试连接")
                                .font(BoardFont.sans(15.5, weight: .medium))
                                .foregroundStyle(canApplyDirect ? BoardTheme.accent : ClaudePalette.placeholderInk)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudeSettingsRowButtonStyle())
                    .disabled(!canApplyDirect)
                }
                .padding(.horizontal, 20)
            }
            .claudeCard()

            Text("API Key 与检索密钥使用系统钥匙串 `AfterFirstUnlockThisDeviceOnly` 本地存储。仅开启原生搜索时直连上游域名；启用兜底检索时会请求所选搜索引擎（Tavily 或 DuckDuckGo）。")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 20)
                .padding(.top, 8)

            ClaudeSectionHeader(title: "联网搜索策略", leading: 20, top: 22, bottom: 10)
            VStack(spacing: 0) {
                ForEach(Array(DirectWebSearchMode.allCases.enumerated()), id: \.element.id) { index, mode in
                    Button {
                        ClaudeHaptics.impact()
                        webSearchMode = mode
                    } label: {
                        HStack(spacing: 12) {
                            Text(mode.title)
                                .font(BoardFont.sans(15))
                                .foregroundStyle(ClaudePalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            if webSearchMode == mode {
                                ClaudeGlyph.check.sized(13)
                                    .foregroundStyle(BoardTheme.accent)
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudeSettingsRowButtonStyle())
                    if index + 1 < DirectWebSearchMode.allCases.count || shouldShowTavilyRow {
                        ClaudeDivider(leading: 20, trailing: 20)
                    }
                }
                if shouldShowTavilyRow {
                    channelFieldRow(title: "Tavily Key", placeholder: "tvly-...（可选，增强中文搜索）", text: $tavilyKey, secure: true, keyboard: .asciiCapable)
                }
            }
            .claudeCard()

            Text(searchStrategyHint)
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var gatewayModeSections: some View {
        VStack(alignment: .leading, spacing: 0) {
            ClaudeSectionHeader(title: "Mac 网关状态", leading: 20, top: 22, bottom: 10)
            VStack(spacing: 0) {
                HStack {
                    Text("当前地址")
                        .font(BoardFont.sans(15.5))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer()
                    Text(ClaudeChatClient.displayHost)
                        .font(BoardFont.sans(14.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 50)

                ClaudeDivider(leading: 20, trailing: 20)

                HStack {
                    Text("默认模型")
                        .font(BoardFont.sans(15.5))
                        .foregroundStyle(ClaudePalette.ink)
                    Spacer()
                    Text(
                        !store.isDirectMode
                            ? (store.healthStatus?.model ?? (ClaudeChatClient.isConfigured ? "待检测" : "未连接"))
                            : (ClaudeChatClient.isConfigured ? "切换后检测" : "未配对")
                    )
                        .font(BoardFont.sans(14.5))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 50)

                ClaudeDivider(leading: 20, trailing: 20)

                HStack {
                    Button {
                        switchToGatewayAndReconnect()
                    } label: {
                        HStack(spacing: 6) {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            }
                            Text(isTesting ? "正在连接 Mac 网关…" : "启用 Mac 网关并重连")
                                .font(BoardFont.sans(15.5, weight: .medium))
                                .foregroundStyle(isTesting ? ClaudePalette.placeholderInk : BoardTheme.accent)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(ClaudeSettingsRowButtonStyle())
                    .disabled(isTesting)
                }
                .padding(.horizontal, 20)
            }
            .claudeCard()
        }
    }

    private var shouldShowTavilyRow: Bool {
        webSearchMode == .tavily || (webSearchMode == .auto && !supportsNativeSearch)
    }

    private var searchStrategyHint: String {
        if webSearchMode == .off {
            return "已关闭直连模式的联网检索，模型仅依靠自身知识回答。"
        }
        if supportsNativeSearch && webSearchMode != .tavily {
            return "当前接口支持原生联网搜索：\(selectedPreset.searchHint)"
        }
        if webSearchMode == .tavily && tavilyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "已选择 Tavily 检索增强，请填写上方的 Tavily API Key，或切回「自动」使用零密钥通用检索兜底。"
        }
        return "当前中转或模型不提供官方原生 search 工具，将优先使用 Tavily Key（若已填写），否则自动通过零密钥轻量检索提取网页摘要与来源。"
    }

    private func channelFieldRow(
        title: String,
        placeholder: String,
        text: Binding<String>,
        secure: Bool,
        keyboard: UIKeyboardType
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(BoardFont.sans(15.5))
                .foregroundStyle(ClaudePalette.ink)
                .frame(width: 78, alignment: .leading)
            Group {
                if secure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(keyboard)
                }
            }
            .font(BoardFont.sans(15))
            .foregroundStyle(ClaudePalette.ink)
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 52)
    }

    private func applyPreset(_ preset: DirectChatPreset) {
        presetID = preset.id
        providerProtocol = preset.providerProtocol
        if !preset.defaultBaseURL.isEmpty {
            baseURL = preset.defaultBaseURL
        }
        if !preset.defaultModel.isEmpty {
            model = preset.defaultModel
        }
    }

    private func saveAndTestDirect() {
        isTesting = true
        statusMessage = nil
        statusIsError = false
        do {
            let trimmedURL = DirectChatURLHelper.normalizedBaseURL(baseURL)
            guard let comps = URLComponents(string: trimmedURL),
                  let scheme = comps.scheme?.lowercased(),
                  let host = comps.host, !host.isEmpty,
                  scheme == "https" || (scheme == "http" && ConnectionSettings.isPrivateOrLocalHost(host)) else {
                throw DirectChatError.invalidURL
            }
            try DirectChatSettings.save(
                mode: .direct,
                presetID: presetID,
                providerProtocol: providerProtocol,
                baseURL: trimmedURL,
                model: model,
                apiKey: apiKey,
                webSearchMode: webSearchMode,
                tavilyKey: tavilyKey
            )
            baseURL = DirectChatSettings.baseURL
            model = DirectChatSettings.model
        } catch {
            isTesting = false
            statusIsError = true
            statusMessage = error.localizedDescription
            return
        }
        Task {
            await store.reloadChannelConfiguration(dashboardStore: dashboardStore)
            isTesting = false
            if store.healthStatus?.ok == true {
                statusIsError = false
                statusMessage = "连接成功 · 模型 \(store.healthStatus?.model ?? model) · 直连通道就绪"
            } else {
                statusIsError = true
                statusMessage = "已保存配置，但连接检测失败：\(store.healthError ?? "请检查地址、模型名与密钥")"
            }
        }
    }

    private func switchToGatewayAndReconnect() {
        isTesting = true
        statusMessage = nil
        statusIsError = false
        DirectChatSettings.channelMode = .gateway
        Task {
            await store.reloadChannelConfiguration(dashboardStore: dashboardStore)
            isTesting = false
            if store.healthStatus?.ok == true {
                statusIsError = false
                statusMessage = "已切回 Mac 网关 · 模型 \(store.healthStatus?.model ?? "默认")"
            } else {
                statusIsError = !ClaudeChatClient.isConfigured
                statusMessage = store.healthError ?? (ClaudeChatClient.isConfigured ? "Mac 网关暂未连通" : "请先在「设置 → 连接」完成 Mac 配对")
            }
        }
    }
}

enum ClaudeSettingsLayout {
    static let margin: CGFloat = 20
    static let rowHeight: CGFloat = 54
    static var divider: some View { ClaudeDivider(leading: 58, trailing: margin) }
    static func header(_ title: String) -> some View {
        ClaudeSectionHeader(title: title, leading: margin, top: 26, bottom: 12)
    }
}

struct ClaudeSettingsRowContent<Trailing: View>: View {
    let icon: Image
    let title: String
    let tint: Color?
    let iconTint: Color?
    let trailing: Trailing

    init(
        icon: Image,
        title: String,
        tint: Color? = nil,
        iconTint: Color? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.tint = tint
        self.iconTint = iconTint
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 15) {
            icon
                .resizable()
                .scaledToFit()
                .frame(width: ClaudeGlyph.Size.emphasis, height: ClaudeGlyph.Size.emphasis)
                .foregroundStyle(iconTint ?? tint ?? ClaudePalette.mutedInk)
                .frame(width: 24)
                .accessibilityHidden(true)
            Text(title)
                .font(BoardFont.sans(16))
                .foregroundStyle(tint ?? ClaudePalette.ink)
            Spacer(minLength: 8)
            trailing
        }
        .padding(.leading, 20)
        .padding(.trailing, 22)
        .frame(height: ClaudeSettingsLayout.rowHeight)
        .contentShape(Rectangle())
    }
}

private struct ClaudeSettingsChevron: View {
    var body: some View {
        ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
            .foregroundStyle(Color(red: 137 / 255.0, green: 135 / 255.0, blue: 130 / 255.0))
    }
}

/// 本地缓存存储管理页面（参考 ChatGPT 存储页的简洁卡片结构，无云端配额）。
private struct ClaudeStoragePage: View {
    private enum ClearTarget: Identifiable {
        case media
        case code
        case quickLook
        case all
        var id: Self { self }

        var title: String {
            switch self {
            case .media: "清理图片与媒体缓存？"
            case .code: "清理会话与列表缓存？"
            case .quickLook: "清理临时预览缓存？"
            case .all: "清理全部本地缓存？"
            }
        }

        var message: String {
            switch self {
            case .media: "已缓存的预览图与高清原图会被移除，下次查看时将重新从 Mac 或网络加载。"
            case .code: "离线会话列表和时间线快照会被移除，不会影响 Mac 上的真实对话数据。"
            case .quickLook: "仅移除快速查看和音视频播放生成的临时文件。"
            case .all: "将清空所有本地图片、会话快照和临时预览文件，不会删除 Mac 上的任何数据。"
            }
        }
    }

    @State private var mediaBytes: Int64 = 0
    @State private var codeBytes: Int64 = 0
    @State private var quickLookBytes: Int64 = 0
    @State private var isCalculating = true
    @State private var isClearing = false
    @State private var pendingClear: ClearTarget?
    @Environment(\.dismiss) private var dismiss

    private let totalCapBytes: Int64 = MediaDiskCache.maxDiskBytes + CodeDiskCache.maxDiskBytes
    private var totalBytes: Int64 { mediaBytes + codeBytes + quickLookBytes }
    private var usageRatio: Double {
        guard totalCapBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(totalBytes) / Double(totalCapBytes)))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 顶部容量摘要与进度条
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(isCalculating ? "正在计算…" : "已用 \(MediaDiskCache.formattedSize(totalBytes))，上限 \(MediaDiskCache.formattedSize(totalCapBytes))")
                            .font(BoardFont.sans(15.5, weight: .medium))
                            .foregroundStyle(ClaudePalette.ink)
                        Spacer(minLength: 0)
                    }

                    GeometryReader { proxy in
                        let width = max(0, proxy.size.width)
                        let fillWidth = totalBytes > 0 ? max(10, width * usageRatio) : 0
                        ZStack(alignment: .leading) {
                            Capsule(style: .continuous)
                                .fill(Color(uiColor: UIColor { traits in
                                    traits.userInterfaceStyle == .dark
                                        ? UIColor(white: 1, alpha: 0.12)
                                        : UIColor(white: 0, alpha: 0.06)
                                }))
                            if fillWidth > 0 {
                                Capsule(style: .continuous)
                                    .fill(ClaudePalette.ink)
                                    .frame(width: fillWidth)
                            }
                        }
                    }
                    .frame(height: 10)
                    .animation(ClaudeMotion.smooth, value: usageRatio)
                }
                .padding(.horizontal, 6)

                // 分组白卡（参考 ChatGPT 存储页样式）
                VStack(spacing: 0) {
                    storageRow(title: "图片与媒体", bytes: mediaBytes) {
                        pendingClear = .media
                    }
                    ClaudeDivider(leading: 20, trailing: 20)
                    storageRow(title: "会话与列表", bytes: codeBytes) {
                        pendingClear = .code
                    }
                    ClaudeDivider(leading: 20, trailing: 20)
                    storageRow(title: "临时预览", bytes: quickLookBytes) {
                        pendingClear = .quickLook
                    }
                }
                .claudeCard()

                Button {
                    ClaudeHaptics.impact()
                    pendingClear = .all
                } label: {
                    HStack(spacing: 8) {
                        if isClearing {
                            ProgressView().controlSize(.small)
                        }
                        Text("清理全部缓存")
                            .font(BoardFont.sans(15.5, weight: .medium))
                            .foregroundStyle(totalBytes > 0 ? Color.red : ClaudePalette.mutedInk)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 50)
                    .contentShape(Rectangle())
                }
                .buttonStyle(ClaudeSettingsRowButtonStyle())
                .disabled(isClearing || totalBytes == 0)
                .claudeCard()

                Text("TokenBoard 仅保存本机缓存（无云端配额）。图片预览会自动压缩缓存，点击大图时按需加载高清原图；超出 1 GB 或 30 天未访问的缓存会在后台自动清理。")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .padding(.horizontal, 6)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 36)
        }
        .background(ClaudePalette.groupedBackground.ignoresSafeArea())
        .background(ClaudeInteractivePopEnabler(enabled: true))
        .appTitledHeader("存储", leadingLabel: "返回设置", leadingGlyph: .back)
        .task { await refreshSizes() }
        .alert(
            pendingClear?.title ?? "",
            isPresented: Binding(
                get: { pendingClear != nil },
                set: { if !$0 { pendingClear = nil } }
            )
        ) {
            Button("取消", role: .cancel) { pendingClear = nil }
            Button("清理", role: .destructive) {
                guard let target = pendingClear else { return }
                pendingClear = nil
                Task { await performClear(target) }
            }
        } message: {
            Text(pendingClear?.message ?? "")
        }
    }

    private func storageRow(title: String, bytes: Int64, action: @escaping () -> Void) -> some View {
        Button {
            ClaudeHaptics.selection()
            action()
        } label: {
            HStack(spacing: 12) {
                Text(title)
                    .font(BoardFont.sans(16))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 8)
                Text(isCalculating ? "…" : MediaDiskCache.formattedSize(bytes))
                    .font(BoardFont.sans(15.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .monospacedDigit()
                ClaudeSettingsChevron()
            }
            .padding(.horizontal, 20)
            .frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(ClaudeSettingsRowButtonStyle())
        .disabled(isClearing || bytes == 0)
    }

    private func refreshSizes() async {
        isCalculating = true
        let result = await Task.detached(priority: .utility) { () -> (Int64, Int64, Int64) in
            let m = MediaDiskCache.shared.currentSizeBytes()
            let c = CodeDiskCache.totalCacheSizeBytes()
            let q = QuickLookPreviewCache.currentSizeBytes()
            return (m, c, q)
        }.value
        mediaBytes = result.0
        codeBytes = result.1
        quickLookBytes = result.2
        isCalculating = false
    }

    private func performClear(_ target: ClearTarget) async {
        isClearing = true
        defer { isClearing = false }
        switch target {
        case .media:
            await MediaDiskCache.shared.clearAll()
        case .code:
            await Task.detached(priority: .utility) {
                CodeDiskCache.clearAllCaches()
            }.value
        case .quickLook:
            await Task.detached(priority: .utility) {
                QuickLookPreviewCache.clearAll()
            }.value
        case .all:
            await MediaDiskCache.shared.clearAll()
            await Task.detached(priority: .utility) {
                CodeDiskCache.clearAllCaches()
                QuickLookPreviewCache.clearAll()
            }.value
        }
        ClaudeHaptics.impact()
        await refreshSizes()
    }
}

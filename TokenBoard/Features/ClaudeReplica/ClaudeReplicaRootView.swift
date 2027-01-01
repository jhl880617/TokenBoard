import SwiftUI

/// Claude iOS 复刻版根容器：承载推拉式左侧边栏抽屉、主对话区 / </> Code 模式切换及设置弹窗。
struct ClaudeReplicaRootView: View {
    var dashboardStore = DashboardStore(repository: DemoSnapshotRepository())
    var quotaReminders = QuotaReminderService()

    @State private var store = ClaudeChatStore()
    @State private var codeStore = CodeStore()
    @FocusState private var isComposerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    @State private var sidebarMotion = ClaudeSidebarMotion()
    @State private var isClosingSidebarForNavigation = false
    @Environment(\.claudeSplashVisible) private var splashVisible
    @State private var handledStartupFocus = false
    @State private var debugPreviewPath: String?
    @State private var returnMotion = ClaudeReturnMotion()
    @State private var recentFilter: ClaudeSessionFilter = .all
    @State private var selectingRecent = false
    @State private var isProjectSearching = false
    @State private var isCodeSearching = false
    @State private var usageDockVisibility = ClaudeDockVisibilityTracker()
    @State private var pendingPairingURL: URL?
    @State private var pendingPairingDeviceName = "Mac"
    @State private var pendingPairingTargets = ""
    @State private var showPairingURLAlert = false
    @State private var settingsEntry: ClaudeSettingsRoute?
    @State private var dismissedLANNotice = false
    @State private var connectionStage = AppConnectionStage.unpaired
    @State private var gatewayConfigured = ConnectionSettings.configured
    @State private var t3Configured = T3Settings.isConfigured
    @AppStorage("tokenboard.onboarding.chatSetupCompleted") private var chatSetupCompleted = false
    @AppStorage("tokenboard.onboarding.inProgress") private var onboardingInProgress = false

    @State private var dockMenuTab: ClaudeDockTab?
    @State private var dockSelectionTriggers: [ClaudeDockTab: Int] = [:]
    @State private var dockBarVisualHeight: CGFloat = 0
    @State private var codeSessionReturnStack: [String] = []
    @AppStorage(ClaudeDockTab.orderPreferenceKey) private var dockTabOrderRaw = ClaudeDockTab.defaultOrderRaw
    @AppStorage(ClaudeDockTab.hiddenPreferenceKey) private var dockHiddenTabsRaw = ""
    @AppStorage(ClaudeFeaturePreference.startPageKey) private var startPageRaw = ClaudeStartPage.chat.rawValue
    @AppStorage(ClaudeFeaturePreference.lastUsedTabKey) private var lastUsedDockTabRaw = ClaudeDockTab.chat.rawValue
    @State private var appliedStartPage = false

    private var visibleDockTabs: [ClaudeDockTab] {
        ClaudeDockTab.visibleTabs(orderRaw: dockTabOrderRaw, hiddenRaw: dockHiddenTabsRaw)
    }


    private let viewportSpace = "claudeSidebarViewport"

    private var rootPage: some View {
        Group {
            if showsOnboarding {
                TokenBoardOnboardingView(
                    store: store,
                    codeStore: codeStore,
                    dashboardStore: dashboardStore,
                    onGatewayConfigured: { gatewayConfigured = true },
                    onT3OnlyPaired: { finishT3OnlyOnboarding() },
                    onFinished: { finishOnboarding() }
                )
            } else {
                viewport
                    // 侧栏打开时阻止键盘把主内容顶起，避免页面整体上移
                    .ignoresSafeArea(.keyboard, edges: store.isSidebarOpen ? .bottom : [])
            }
        }
    }

    // Keep each modifier group separately type-checked without adding a view wrapper.
    private var rootWithStartup: some View {
        rootPage
        .sheet(isPresented: Binding(
            get: { debugPreviewPath != nil },
            set: { if !$0 { debugPreviewPath = nil } }
        )) {
            MacFilePreviewSheet(path: debugPreviewPath ?? NSHomeDirectory())
        }
        .onChange(of: splashVisible, initial: true) { _, visible in
            guard !visible, !handledStartupFocus else { return }
            handledStartupFocus = true
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--claude-focused") {
                isComposerFocused = true
            }
            #endif
        }
        .onChange(of: store.mode == .recent || (store.mode == .chat && store.returnPage == .recent)) { _, keepsRecent in
            if !keepsRecent {
                recentFilter = .all
                selectingRecent = false
            }
        }
        .onAppear(perform: bootstrapRoot)
        .onChange(of: scenePhase, initial: true) { _, phase in
            store.handleScenePhaseChange(phase)
            codeStore.handleScenePhaseChange(phase)
            if phase == .active {
                gatewayConfigured = ConnectionSettings.configured
                t3Configured = T3Settings.isConfigured
                connectionStage = .current
            }
        }
        .task {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--claude-focused") {
                isComposerFocused = true
                try? await Task.sleep(for: .milliseconds(600))
                if !isComposerFocused {
                    isComposerFocused = true
                }
            }
            #endif
        }
    }

    private var rootWithSheets: some View {
        @Bindable var store = store
        return rootWithStartup
        #if DEBUG
        .onAppear {
            if ProcessInfo.processInfo.arguments.contains("--settings-proof") {
                store.isSettingsPresented = true
            }
        }
        #endif
        .sheet(isPresented: $store.isSettingsPresented, onDismiss: {
            settingsEntry = nil
            connectionStage = .current
            gatewayConfigured = ConnectionSettings.configured
            t3Configured = T3Settings.isConfigured
            Task { await dashboardStore.load() }
        }) {
            ClaudeSettingsSheet(store: store, dashboardStore: dashboardStore, quotaReminders: quotaReminders,
                                codeStore: codeStore, initialRoute: settingsEntry, onConnectionSaved: {
                                    connectionStage = .current
                                    gatewayConfigured = ConnectionSettings.configured
                                    t3Configured = T3Settings.isConfigured
                                    dismissedLANNotice = false
                                })
                .environment(\.colorScheme, colorScheme)
                .presentationDragIndicator(.hidden)
                .presentationCornerRadius(ClaudeRadius.sheet)
        }
        .onAppear { connectionStage = .current }
        .onChange(of: dashboardStore.hasRemoteSnapshot) { _, _ in connectionStage = .current }
        .onChange(of: connectionStage) { _, _ in dismissedLANNotice = false }
        .sheet(item: $store.projectEditor) { request in
            ClaudeProjectEditorSheet(store: store, request: request) { project in
                pushPage {
                    store.mode = .project(project.id, fromList: true)
                }
            }
                .environment(\.colorScheme, colorScheme)
                .tokenBoardSheet(detents: [.medium, .large], dragIndicator: .hidden, background: ClaudePalette.canvas)
        }
    }

    private var rootWithAlerts: some View {
        @Bindable var store = store
        return rootWithSheets
        .alert(
            "重命名",
            isPresented: alertPresentation(for: $store.sessionToRename),
            presenting: store.sessionToRename
        ) { session in
            TextField("会话名称", text: $store.renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") { store.renameSession(session) }
                .disabled(store.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert(
            "删除会话？",
            isPresented: alertPresentation(for: $store.sessionToDelete),
            presenting: store.sessionToDelete
        ) { session in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { store.deleteSession(session) }
        } message: { session in
            Text(store.displayTitle(for: session))
        }
        .alert("会话操作失败", isPresented: Binding(
            get: { store.sessionActionError != nil },
            set: { if !$0 { store.sessionActionError = nil } }
        )) {
            Button("好", role: .cancel) { store.sessionActionError = nil }
        } message: {
            Text(store.sessionActionError ?? "")
        }
        .alert(
            "删除项目？",
            isPresented: alertPresentation(for: $store.projectToDelete),
            presenting: store.projectToDelete
        ) { project in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                store.deleteProject(project.id)
                if store.mode.projectID == project.id {
                    withAnimation(reduceMotion ? nil : ClaudeMotion.smooth) {
                        store.mode = .projects
                    }
                }
            }
        } message: { _ in
            Text("项目中的会话将返回最近列表。")
        }
    }

    // Preserve item-backed dismissal while using SwiftUI's data-presenting alert.
    private func alertPresentation<Item>(for item: Binding<Item?>) -> Binding<Bool> {
        Binding(
            get: { item.wrappedValue != nil },
            set: { presented in
                if !presented { item.wrappedValue = nil }
            }
        )
    }

    var body: some View {
        rootWithAlerts
        .onOpenURL { url in
            handleIncomingPairingURL(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .tokenboardGatewayPairingCompleted)) { _ in
            gatewayConfigured = ConnectionSettings.configured
            Task {
                if await T3AutoPairing.pairFromGatewayIfNeeded() {
                    codeStore.notifyConfigurationChanged()
                }
            }
        }
        .alert("导入 Mac 配对信息", isPresented: $showPairingURLAlert) {
            Button("取消", role: .cancel) {
                pendingPairingURL = nil
            }
            Button("确认导入并连接") {
                if let url = pendingPairingURL {
                    pendingPairingURL = nil
                    if (try? ConnectionSettings.importPairingText(url.absoluteString)) != nil {
                        handlePairingCompleted()
                        store.mode = .code
                    } else {
                        store.sessionActionError = "配对链接无效，请确认包含有效地址与访问令牌。"
                    }
                }
            }
        } message: {
            Text(
                pendingPairingTargets.isEmpty
                    ? "是否将「\(pendingPairingDeviceName)」的通道配置与访问令牌写入本机钥匙串？"
                    : "是否将「\(pendingPairingDeviceName)」的以下地址与访问令牌写入本机钥匙串？\n\(pendingPairingTargets)"
            )
        }
        .onChange(of: store.mode) { oldMode, newMode in
            handleModeChange(from: oldMode, to: newMode)
        }
        .onChange(of: dockHiddenTabsRaw) { _, _ in
            ensureVisibleDockTab()
        }
        .onAppear {
            ensureVisibleDockTab()
        }
    }

    private func bootstrapRoot() {
        store.bootstrap()
        resolveOnboarding()
        if !showsOnboarding && !appliedStartPage {
            appliedStartPage = true
            store.mode = ClaudeStartPage.resolve(
                raw: startPageRaw,
                lastUsedRaw: lastUsedDockTabRaw,
                visibleTabs: visibleDockTabs
            )
        }
        #if DEBUG
        // 验收用：直接停在第 N% 的抽屉进度，检查跟手中途的布局与是否有重影。
        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "--claude-drag-progress"),
           idx + 1 < args.count,
           let value = Double(args[idx + 1]) {
            sidebarMotion.dragProgress = min(1, max(0, value))
        }
        if args.contains("--claude-project-editor") {
            store.projectEditor = ClaudeProjectEditorRequest(project: nil)
        }
        if args.contains("--claude-code-demo") || args.contains("--claude-code-empty-demo")
            || args.contains("--claude-code-live") || args.contains("--claude-code-live-home") {
            store.mode = .code
        }
        if let idx = args.firstIndex(of: "--file-preview"), idx + 1 < args.count {
            debugPreviewPath = args[idx + 1]
        }
        if let idx = args.firstIndex(of: "--claude-code-open"), idx + 1 < args.count {
            store.mode = .codeSession(args[idx + 1])
        }
        if let idx = args.firstIndex(of: "--debug-unpin"), idx + 1 < args.count {
            let target = args[idx + 1]
            Task {
                do {
                    try await codeStore.organizeSession(id: target, action: "unpin")
                    print("tokenboard.debug.unpin.ok")
                } catch {
                    print("tokenboard.debug.unpin.fail \(error)")
                }
            }
        }
        if let idx = args.firstIndex(of: "--debug-pin"), idx + 1 < args.count {
            let target = args[idx + 1]
            Task {
                do {
                    try await codeStore.organizeSession(id: target, action: "pin")
                    print("tokenboard.debug.pin.ok")
                } catch {
                    print("tokenboard.debug.pin.fail \(error)")
                }
            }
        }
        if args.contains("--debug-attach-test") {
            Task { await T3CodeBackend.shared.debugAttachmentRoundTrip() }
        }
        if args.contains("--debug-auto-pair") {
            Task {
                try? ConnectionSettings.importProvisionIfPresent()
                guard ConnectionSettings.configured else { return }
                gatewayConfigured = true
                NotificationCenter.default.post(name: .tokenboardGatewayPairingCompleted, object: nil)
            }
        }
        if args.contains("--claude-code-session-demo") || args.contains("--claude-code-diff-demo"),
           let sid = CodeDemoFixtures.demoSessions.first?.id {
            store.mode = .codeSession(sid)
        }
        #endif
    }

    private func handleModeChange(from oldMode: ClaudeReplicaMode, to newMode: ClaudeReplicaMode) {
        if let tab = newMode.dockTab {
            lastUsedDockTabRaw = tab.rawValue
        }
        if oldMode.codeSessionID != nil && newMode.codeSessionID == nil {
            codeSessionReturnStack.removeAll()
            // 延后一拍清理会话状态，避免在 CodeSessionView 卸载同一帧同步触发二次重绘与卡顿。
            Task { @MainActor in
                guard store.mode.codeSessionID == nil else { return }
                codeStore.leaveSession()
            }
        }
        if newMode != .usage {
            usageDockVisibility.reset()
        }
    }

    private func ensureVisibleDockTab() {
        let visible = visibleDockTabs
        guard let currentTab = store.mode.dockTab, !visible.contains(currentTab) else { return }
        if store.mode.codeSessionID != nil {
            codeStore.leaveSession()
        }
        store.returnPage = nil
        store.mode = visible.first?.rootMode ?? .chat
    }

    private func handleIncomingPairingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "tokenboard" else { return }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == "pair" else { return }
        let items = components.queryItems ?? []
        let device = items.first(where: { $0.name == "device" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets = ["lan", "tailscale", "tunnel"].compactMap { key -> String? in
            guard let raw = items.first(where: { $0.name == key })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { return nil }
            return raw
        }
        pendingPairingDeviceName = (device?.isEmpty == false ? device! : "Mac")
        pendingPairingTargets = targets.joined(separator: "\n")
        pendingPairingURL = url
        showPairingURLAlert = true
    }

    private func showSettings(_ route: ClaudeSettingsRoute) {
        settingsEntry = route
        store.isSettingsPresented = true
    }

    private var showsOnboarding: Bool {
        (!gatewayConfigured && !t3Configured) || !chatSetupCompleted
    }

    private func resolveOnboarding() {
        gatewayConfigured = ConnectionSettings.configured
        t3Configured = T3Settings.isConfigured
        guard !chatSetupCompleted else {
            onboardingInProgress = false
            return
        }
        if t3Configured && !gatewayConfigured && !onboardingInProgress {
            chatSetupCompleted = true
            onboardingInProgress = false
            store.mode = .code
            return
        }
        if gatewayConfigured, !onboardingInProgress, hasExistingChatData {
            chatSetupCompleted = true
            onboardingInProgress = false
            return
        }
        onboardingInProgress = true
    }

    private var hasExistingChatData: Bool {
        if !store.sessions.isEmpty { return true }
        if DirectChatSettings.isConfigured { return true }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: DirectChatSettings.presetIDKey) != nil { return true }
        if defaults.object(forKey: ChatGatewayModelSettings.modelKey) != nil { return true }
        return false
    }

    private func finishT3OnlyOnboarding() {
        chatSetupCompleted = true
        onboardingInProgress = false
        gatewayConfigured = ConnectionSettings.configured
        t3Configured = T3Settings.isConfigured
        connectionStage = .current
        dismissedLANNotice = false
        store.mode = .code
        codeStore.notifyConfigurationChanged()
        Task {
            await dashboardStore.refresh()
        }
    }

    private func finishOnboarding() {
        chatSetupCompleted = true
        onboardingInProgress = false
        gatewayConfigured = ConnectionSettings.configured
        t3Configured = T3Settings.isConfigured
        connectionStage = .current
        dismissedLANNotice = false
        store.mode = gatewayConfigured ? .chat : .code
        Task {
            if gatewayConfigured {
                async let health: Void = store.checkHealth(force: true)
                async let dashboard: Void = dashboardStore.refresh()
                _ = await (health, dashboard)
            } else {
                await dashboardStore.refresh()
            }
        }
    }

    private func handlePairingCompleted() {
        gatewayConfigured = ConnectionSettings.configured
        connectionStage = .current
        dismissedLANNotice = false
        codeStore.notifyConfigurationChanged()
        Task {
            await ConnectionRouter.shared.invalidate()
            async let health: Void = store.checkHealth(force: true)
            async let dashboard: Void = dashboardStore.refresh()
            _ = await (health, dashboard)
        }
    }

    @ViewBuilder
    private func mainPane(
        page: ClaudeReplicaMode,
        width: CGFloat,
        topInset: CGFloat,
        usesSharedConversationControls: Bool
    ) -> some View {
        switch page {
        case .chat:
            ClaudeChatView(
                store: store,
                isComposerFocused: $isComposerFocused,
                topInset: topInset,
                onOpenSidebar: { setSidebar(open: true, feedback: true) },
                onGoBack: { returnByButton(width: width) },
                usesSharedConversationControls: usesSharedConversationControls
            )
            .id(store.conversationVisit)
        case .code:
            ClaudeCodeModeView(
                store: store,
                codeStore: codeStore,
                isSearching: $isCodeSearching,
                onOpenSidebar: { setSidebar(open: true, feedback: true) },
                onOpenSession: { sid in
                    codeStore.prepareSessionCache(sid)
                    pushPage { store.mode = .codeSession(sid) }
                },
                onOpenConnectors: { showSettings(.connectors) },
                showsLANNotice: T3Settings.isConfigured && !T3Settings.hasRemoteRoute && !dismissedLANNotice,
                onDismissLANNotice: { dismissedLANNotice = true }
            )
        case .codeSession(let sid):
            CodeSessionView(
                store: codeStore,
                sessionID: sid,
                goBack: { returnByButton(width: width) },
                onOpenSession: { newID in
                    guard newID != sid else { return }
                    codeSessionReturnStack.append(sid)
                    codeStore.prepareSessionCache(newID)
                    pushPage { store.mode = .codeSession(newID) }
                },
                topInset: topInset,
                waitForPushTransition: { await returnMotion.waitForPushIfNeeded() }
            )
        case .usage:
            DashboardView(
                store: dashboardStore, stage: dashboardStore.usesGatewayRepository ? connectionStage : nil,
                showLANNotice: !dismissedLANNotice,
                onOpenConnectors: { showSettings(.connectors) },
                onOpenChatChannel: { showSettings(.chatChannel) },
                onPaired: { handlePairingCompleted() },
                onDismissLANNotice: { dismissedLANNotice = true },
                onOpenSidebar: { setSidebar(open: true, feedback: true) }
            )
            .environment(\.claudeDockVisibility, usageDockVisibility)
        case .recent, .projects, .project:
            ClaudeBrowseView(
                store: store,
                page: page,
                push: pushPage,
                openSidebar: { setSidebar(open: true, feedback: true) },
                goBack: { returnByButton(width: width) },
                sessionFilter: $recentFilter,
                selecting: $selectingRecent,
                isProjectSearching: $isProjectSearching
            )

        }
    }

    private func showsDock(for page: ClaudeReplicaMode) -> Bool {
        if case .project(_, fromList: true) = store.mode { return false }
        let isRootTab: Bool = switch page {
        case .chat: store.returnPage == nil
        case .projects, .code: true
        case .usage: !usageDockVisibility.hasActiveSubpage
        case .recent: false
        case .project(_, let fromList): !fromList
        case .codeSession: false
        }
        return isRootTab && !isComposerFocused && !selectingRecent && !isProjectSearching && !isCodeSearching
    }

    private func bottomDockBar(bottomInset: CGFloat, extendsTopFade: Bool) -> some View {
        LiquidGlassDockBar(
            tabs: visibleDockTabs,
            selectedTab: store.mode.dockTab,
            triggers: dockSelectionTriggers,
            reduceMotion: reduceMotion,
            onSelect: { tab in
                selectDockTab(tab)
            },
            onLongPress: { tab in
                guard tab == .chat || tab == .projects else { return }
                ClaudeHaptics.impact()
                withAnimation(FamilySpring.resolve(FamilySpring.tray, reduceMotion: reduceMotion)) {
                    dockMenuTab = tab
                }
            }
        )
        .padding(.top, extendsTopFade ? 14 : 4)
        .padding(.bottom, -min(8, max(0, bottomInset - 12)))
        .frame(maxWidth: .infinity)
        .background {
            ClaudeProgressiveDockBlur(extendsUpward: extendsTopFade)
                .padding(.top, extendsTopFade ? -32 : 0)
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(dockBarVisualHeight - height) > 0.5 { dockBarVisualHeight = height }
        }
    }

    private func selectDockTab(_ tab: ClaudeDockTab) {
        if dockMenuTab != nil {
            withAnimation(reduceMotion ? nil : ClaudeMotion.quick) {
                dockMenuTab = nil
            }
        }
        ClaudeHaptics.impact()
        dockSelectionTriggers[tab, default: 0] += 1
        isComposerFocused = false
        isProjectSearching = false
        isCodeSearching = false
        codeSessionReturnStack.removeAll()
        store.returnPage = nil
        if store.mode != tab.rootMode {
            withAnimation(reduceMotion ? nil : ClaudeMotion.standard) {
                store.mode = tab.rootMode
            }
        } else if tab == .chat && (store.activeSessionId != nil || !store.messages.isEmpty) && !store.isStreaming {
            store.startNewChat(incognito: false)
        }
    }

    @ViewBuilder
    private func dockQuickMenuOverlay(for tab: ClaudeDockTab, viewportWidth: CGFloat) -> some View {
        let menuWidth: CGFloat = 248
        let tabs = visibleDockTabs
        let tabCount = max(1, tabs.count)
        let tabIndex = tabs.firstIndex(of: tab) ?? 0
        let itemWidth = LiquidGlassDockBar.slotWidth(for: tabCount)
        let itemSpacing: CGFloat = 0
        let totalDockWidth = CGFloat(tabCount) * itemWidth + LiquidGlassDockBar.barHorizontalPadding * 2
        let dockLeading = max(0, (viewportWidth - totalDockWidth) / 2) + LiquidGlassDockBar.barHorizontalPadding
        let tabCenterX = dockLeading + CGFloat(tabIndex) * (itemWidth + itemSpacing) + itemWidth / 2
        let leadingPadding = min(max(16, tabCenterX - 42), max(16, viewportWidth - menuWidth - 16))

        ZStack(alignment: .bottomLeading) {
            ClaudePalette.canvas.opacity(0.62)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : ClaudeMotion.quick) {
                        dockMenuTab = nil
                    }
                }

            VStack(alignment: .leading, spacing: 0) {
                if tab == .projects {
                    let items = Array(store.projects.filter { !$0.isArchived }.prefix(4))
                    ForEach(items) { project in
                        Button {
                            dismissDockMenu {
                                store.mode = .project(project.id, fromList: false)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ClaudeGlyph.projects.sized(17)
                                    .foregroundStyle(project.accentColor)
                                    .frame(width: 22)
                                Text(project.title)
                                    .font(BoardFont.sans(16))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 18)
                            .frame(height: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        dismissDockMenu {
                            store.projectEditor = ClaudeProjectEditorRequest(project: nil)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            ClaudeGlyph.plus.sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.ink)
                                .frame(width: 22)
                            Text("新建项目")
                                .font(BoardFont.sans(16, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 18)
                        .frame(height: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else if tab == .chat {
                    let items = Array(store.sessions.filter { !store.isArchived($0) }.prefix(4))
                    ForEach(items) { session in
                        Button {
                            dismissDockMenu {
                                store.selectSession(session)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                ClaudeGlyph.chat.sized(17)
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .frame(width: 22)
                                Text(store.displayTitle(for: session))
                                    .font(BoardFont.sans(16))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                            }
                            .padding(.horizontal, 18)
                            .frame(height: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        dismissDockMenu {
                            store.startNewChat(incognito: false)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            ClaudeGlyph.plus.sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.ink)
                                .frame(width: 22)
                            Text("新建对话")
                                .font(BoardFont.sans(16, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer(minLength: 8)
                        }
                        .padding(.horizontal, 18)
                        .frame(height: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.vertical, 8)
            .frame(width: menuWidth)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(ClaudePalette.surface)
                    .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .stroke(ClaudePalette.separator, lineWidth: 0.5)
            )
            .padding(.leading, leadingPadding)
            .padding(.bottom, 64)
            .transition(.scale(scale: 0.92, anchor: .bottomLeading).combined(with: .opacity))
        }
    }

    private func dismissDockMenu(_ action: @escaping () -> Void) {
        ClaudeHaptics.impact()
        withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
            dockMenuTab = nil
        }
        action()
    }

    private func pushPage(_ action: () -> Void) {
        guard !returnMotion.isPushing, !returnMotion.isSettling else { return }
        returnMotion.beginPush()
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3), completionCriteria: .logicallyComplete) {
            action()
        } completion: {
            returnMotion.endPush()
        }
    }

    private var returnDestination: ClaudeReplicaMode? {
        switch store.mode {
        case .chat: store.returnPage
        case .recent: .chat
        case .project(_, fromList: true): .projects
        case .codeSession: codeSessionReturnStack.last.map { .codeSession($0) } ?? .code
        default: nil
        }
    }

    private struct PageStackEntry: Identifiable, Hashable {
        let depth: Int
        let mode: ClaudeReplicaMode

        var id: Self { self }
    }

    private var pageStack: [PageStackEntry] {
        var modes = [store.mode]
        if let parent = returnDestination {
            modes.insert(parent, at: 0)
            if case .project(_, fromList: true) = parent {
                modes.insert(.projects, at: 0)
            } else if parent == .recent {
                modes.insert(.chat, at: 0)
            }
        }
        return modes.enumerated().map { PageStackEntry(depth: $0.offset, mode: $0.element) }
    }

    private func closeSidebarAndNavigate(_ action: @escaping () -> Void) {
        guard !isClosingSidebarForNavigation else { return }
        isClosingSidebarForNavigation = true
        setSidebar(open: false, alongside: action) {
            isClosingSidebarForNavigation = false
        }
    }

    private func setSidebar(
        open: Bool,
        initialVelocity: Double = 0,
        feedback: Bool = false,
        alongside action: (() -> Void)? = nil,
        completion: @escaping () -> Void = {}
    ) {
        let wasEffectivelyOpen = sidebarMotion.effectiveOpen(isOpen: store.isSidebarOpen)
        if feedback && wasEffectivelyOpen != open {
            ClaudeHaptics.impact()
        }
        if open {
            if isComposerFocused { isComposerFocused = false }
            if isProjectSearching { isProjectSearching = false }
            if isCodeSearching { isCodeSearching = false }
            if dockMenuTab != nil { dockMenuTab = nil }
        }
        let targetProgress: CGFloat = open ? 1 : 0
        let shouldAnimate = !reduceMotion && (wasEffectivelyOpen != open || sidebarMotion.dragProgress != nil)
        sidebarMotion.generation &+= 1
        let animationGeneration = sidebarMotion.generation

        if !shouldAnimate {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                action?()
                sidebarMotion.dragProgress = nil
                sidebarMotion.targetOpen = nil
                sidebarMotion.isAnimating = false
                if store.isSidebarOpen != open {
                    store.isSidebarOpen = open
                }
            }
            completion()
            return
        }

        // 导航切换（点侧栏项）需在关栏前无动画生效；纯开关侧栏时不改 store.isSidebarOpen，
        // 彻底避免第 0 帧触发根视图/当前页面/键盘安全区全量重建导致掉帧。
        if let action {
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                action()
            }
        }
        sidebarMotion.targetOpen = open
        sidebarMotion.isAnimating = true

        let animation = Animation.interpolatingSpring(
            duration: 0.28, bounce: 0, initialVelocity: initialVelocity
        )
        withAnimation(animation, completionCriteria: .logicallyComplete) {
            sidebarMotion.dragProgress = targetProgress
        } completion: {
            guard sidebarMotion.generation == animationGeneration else { return }
            var finish = Transaction()
            finish.disablesAnimations = true
            withTransaction(finish) {
                if store.isSidebarOpen != open {
                    store.isSidebarOpen = open
                }
                sidebarMotion.dragProgress = nil
                sidebarMotion.targetOpen = nil
                sidebarMotion.isAnimating = false
            }
            completion()
        }
    }

    private var viewport: some View {
        GeometryReader { geo in
            let viewportWidth = geo.size.width
            let sidebarWidth = viewportWidth * 0.762
            let chatFromRecent = store.mode == .chat && store.returnPage == .recent
            let usesSharedConversationControls = chatFromRecent &&
                (store.activeSessionId != nil || !store.messages.isEmpty)

            ZStack(alignment: .leading) {
                ClaudePalette.canvas.ignoresSafeArea()

                ZStack(alignment: .leading) {
                    ClaudePalette.sidebar.ignoresSafeArea()
                    ClaudeSidebarView(store: store, onNavigate: closeSidebarAndNavigate)
                    .frame(width: sidebarWidth)
                    Color.black
                        .ignoresSafeArea()
                        .modifier(ClaudeSidebarShadeLayer(
                            motion: sidebarMotion,
                            isOpen: store.isSidebarOpen
                        ))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .modifier(ClaudeSidebarReveal(
                    motion: sidebarMotion,
                    isOpen: store.isSidebarOpen,
                    sidebarWidth: sidebarWidth
                ))
                .modifier(ClaudeSidebarInteractive(
                    motion: sidebarMotion,
                    isOpen: store.isSidebarOpen,
                    activeWhenOpen: true
                ))

                pageLayers(
                    viewportWidth: viewportWidth, insets: geo.safeAreaInsets,
                    chatFromRecent: chatFromRecent, usesSharedConversationControls: usesSharedConversationControls
                )
                    .frame(width: viewportWidth)
                    .frame(maxHeight: .infinity)
                    .overlay(alignment: .bottomLeading) {
                        if let menuTab = dockMenuTab {
                            dockQuickMenuOverlay(for: menuTab, viewportWidth: viewportWidth)
                                .transition(.familyTray(anchor: .bottom))
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if usesSharedConversationControls || (store.mode == .recent && !selectingRecent) {
                            ClaudeReturnAccessory(
                                motion: returnMotion,
                                width: viewportWidth,
                                store: store,
                                isConversation: usesSharedConversationControls,
                                filter: $recentFilter,
                                isSelecting: $selectingRecent
                            )
                        }
                    }
                    .modifier(ClaudeSidebarMainPaneAccessibility(
                        motion: sidebarMotion,
                        isOpen: store.isSidebarOpen
                    ))
                    .contentShape(Rectangle())
                    .gesture(pagePan(viewportWidth: viewportWidth, sidebarWidth: sidebarWidth))
                    .background {
                        if store.mode.codeSessionID != nil {
                            ClaudeCodePagePan(
                                enabled: true,
                                canBegin: {
                                    !sidebarMotion.effectiveOpen(isOpen: store.isSidebarOpen)
                                        && !returnMotion.isSettling
                                        && !returnMotion.isPushing
                                },
                                update: pagePan(viewportWidth: viewportWidth, sidebarWidth: sidebarWidth).update
                            )
                        }
                    }
                    .overlay {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture {
                                setSidebar(open: false, feedback: true)
                            }
                            .modifier(ClaudeSidebarInteractive(
                                motion: sidebarMotion,
                                isOpen: store.isSidebarOpen,
                                activeWhenOpen: true
                            ))
                    }
                    .allowsHitTesting(!isClosingSidebarForNavigation)
                    .modifier(ClaudeReturnHitTesting(motion: returnMotion))
                    .modifier(ClaudeSidebarPaneTransform(
                        motion: sidebarMotion,
                        isOpen: store.isSidebarOpen,
                        sidebarWidth: sidebarWidth,
                        topInset: geo.safeAreaInsets.top,
                        bottomInset: geo.safeAreaInsets.bottom
                    ))
            }
            .background {
                ClaudeSidebarClosePan(
                    enabled: !isClosingSidebarForNavigation,
                    canBegin: {
                        sidebarMotion.effectiveOpen(isOpen: store.isSidebarOpen)
                            && !returnMotion.isSettling
                            && !returnMotion.isPushing
                    }
                ) { deltaX, velocityX, state in
                    handleSidebarClosePan(deltaX: deltaX, velocityX: velocityX, state: state, sidebarWidth: sidebarWidth)
                }
                .ignoresSafeArea()
            }
            .coordinateSpace(name: viewportSpace)
        }
    }

    private func pageLayers(viewportWidth: CGFloat, insets: EdgeInsets,
                            chatFromRecent: Bool, usesSharedConversationControls: Bool) -> some View {
        let stack = pageStack
        return ZStack {
            if let rootEntry = stack.first {
                let rootPage = rootEntry.mode
                let rootIsFront = stack.count == 1
                let rootIsBehindFront = stack.count == 2
                // 3 层栈（如 .chat -> .recent -> .chat）中底层 .chat 完全被不透明的 .recent 遮挡，
                // 避免同时挂载两个 ClaudeChatView 争抢焦点与消息状态。
                let hidesOccludedDuplicateChat = stack.count >= 3 && rootPage == .chat && store.mode == .chat
                ZStack(alignment: .bottom) {
                    if hidesOccludedDuplicateChat {
                        ClaudePalette.canvas.ignoresSafeArea()
                    } else {
                        mainPane(page: rootPage, width: viewportWidth, topInset: insets.top,
                                 usesSharedConversationControls: rootIsFront && usesSharedConversationControls)
                            .id(rootPage)
                            .transition(.opacity)
                    }

                    if !hidesOccludedDuplicateChat && showsDock(for: rootPage) {
                        let fallbackDockHeight: CGFloat = rootPage != .chat ? 62 : 52
                        let shieldHeight = (dockBarVisualHeight > 1 ? dockBarVisualHeight : fallbackDockHeight) + insets.bottom
                        DockTouchShieldView()
                            .frame(maxWidth: .infinity)
                            .frame(height: shieldHeight)
                            .ignoresSafeArea(edges: .bottom)
                    }
                }
                .safeAreaBar(edge: .bottom, spacing: 0) {
                    if !hidesOccludedDuplicateChat && showsDock(for: rootPage) {
                        bottomDockBar(bottomInset: insets.bottom, extendsTopFade: rootPage != .chat)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : ClaudeMotion.snappy, value: usageDockVisibility.hasActiveSubpage)
                .environment(\.boardBottomBarHeight, (!hidesOccludedDuplicateChat && showsDock(for: rootPage)) ? dockBarVisualHeight : 0)
                .frame(width: viewportWidth)
                .frame(maxHeight: .infinity)
                .background(ClaudePalette.canvas.ignoresSafeArea())
                .modifier(ClaudeRootReturnBackdrop(
                    motion: returnMotion,
                    width: viewportWidth,
                    isBehindFront: rootIsBehindFront,
                    parallax: rootIsBehindFront && ((chatFromRecent && rootPage == .recent) || rootPage == .code)
                ))
                .allowsHitTesting(rootIsFront)
                .accessibilityHidden(!rootIsFront)
                .zIndex(0)
            }

            ForEach(stack.dropFirst()) { entry in
                let front = entry.depth == stack.count - 1
                let behindFront = entry.depth == stack.count - 2
                mainPane(page: entry.mode, width: viewportWidth, topInset: insets.top,
                         usesSharedConversationControls: front && usesSharedConversationControls)
                    .frame(width: viewportWidth)
                    .frame(maxHeight: .infinity)
                    .background(ClaudePalette.canvas.ignoresSafeArea())
                    .modifier(ClaudeReturnTransform(
                        isCodeSession: entry.mode.codeSessionID != nil,
                        motion: returnMotion,
                        width: viewportWidth,
                        isFront: front,
                        isBehindFront: behindFront,
                        parallax: behindFront && chatFromRecent && entry.mode == .recent,
                        topInset: insets.top,
                        bottomInset: insets.bottom
                    ))
                    .allowsHitTesting(front)
                    .accessibilityHidden(!front)
                    .transition(.move(edge: .trailing))
                    .zIndex(Double(entry.depth))
            }
        }
    }

    private func pagePan(viewportWidth: CGFloat, sidebarWidth: CGFloat) -> ClaudePagePan {
        ClaudePagePan(
            enabled: store.mode.codeSessionID == nil,
            canBegin: {
                !sidebarMotion.effectiveOpen(isOpen: store.isSidebarOpen)
                    && !returnMotion.isSettling
                    && !returnMotion.isPushing
            }
        ) { translation, projected, phase in
            guard !returnMotion.isSettling else { return }
            if let destination = returnDestination {
                returnMotion.offset = min(viewportWidth, max(0, translation))
                if phase != .changed {
                    let completed = phase == .ended && projected >= viewportWidth * 0.31
                    settleReturn(to: completed ? destination : nil, width: viewportWidth, projectedOffset: projected)
                }
            } else {
                let distance = max(1, sidebarWidth)
                let currentProgress = min(1, max(0, translation / distance))
                sidebarMotion.dragProgress = currentProgress
                if phase != .changed {
                    let shouldOpen = phase == .ended && projected >= sidebarWidth * 0.32
                    let targetProgress: CGFloat = shouldOpen ? 1 : 0
                    let remaining = (targetProgress - currentProgress) * distance
                    let velocityX = (projected - translation) / 0.15
                    let velocity = abs(remaining) > 1 ? velocityX / remaining : 0
                    setSidebar(open: shouldOpen, initialVelocity: Double(min(3, max(0, velocity))))
                }
            }
        }
    }

    private func returnByButton(width: CGFloat) {
        guard let destination = returnDestination, !returnMotion.isSettling else { return }
        ClaudeHaptics.impact()
        settleReturn(to: destination, width: width)
    }

    private func settleReturn(to destination: ClaudeReplicaMode?, width: CGFloat, projectedOffset: CGFloat? = nil) {
        guard !returnMotion.isSettling else { return }
        let offset = returnMotion.offset
        // 目标略超视口宽度（覆盖左侧 14pt 轮廓阴影外延），避免回弹末段右边残留一条边再突兀消失。
        let target: CGFloat = destination == nil ? 0 : width + 24
        let remaining = target - offset
        let animation: Animation?
        if reduceMotion || abs(remaining) < 1 {
            animation = nil
        } else if destination == nil {
            let velocity = ((projectedOffset ?? offset) - offset) / 0.15
            let relativeVelocity = Double(max(-3, min(3, velocity / remaining)))
            animation = .interpolatingSpring(mass: 1, stiffness: 400, damping: 40, initialVelocity: relativeVelocity)
        } else {
            // 承接松手瞬间的手指速度，避免零初速度缓动造成的“松手顿一下”。
            let velocity = projectedOffset.map { ($0 - offset) / 0.15 } ?? 0
            let relativeVelocity = Double(max(0, min(6, velocity / remaining)))
            animation = .interpolatingSpring(mass: 1, stiffness: 420, damping: 41, initialVelocity: relativeVelocity)
        }
        returnMotion.isSettling = true
        if destination != nil { isComposerFocused = false }
        withAnimation(animation, completionCriteria: .logicallyComplete) {
            returnMotion.offset = target
        } completion: {
            var finish = Transaction()
            finish.disablesAnimations = true
            withTransaction(finish) {
                if let destination {
                    if destination.codeSessionID != nil, !codeSessionReturnStack.isEmpty {
                        codeSessionReturnStack.removeLast()
                    }
                    store.returnPage = nil
                    store.mode = destination
                }
                returnMotion.offset = 0
                returnMotion.isSettling = false
            }
        }
    }

    private func handleSidebarClosePan(
        deltaX: CGFloat,
        velocityX: CGFloat,
        state: UIGestureRecognizer.State,
        sidebarWidth: CGFloat
    ) {
        let distance = max(1, sidebarWidth)
        switch state {
        case .began, .changed:
            sidebarMotion.dragProgress = min(1, max(0, 1 + deltaX / distance))
        case .ended:
            let currentProgress = sidebarMotion.dragProgress ?? min(1, max(0, 1 + deltaX / distance))
            let projectedProgress = 1 + (deltaX + velocityX * 0.15) / distance
            let shouldOpen = projectedProgress >= 0.68
            let targetProgress: CGFloat = shouldOpen ? 1 : 0
            let remaining = (targetProgress - currentProgress) * distance
            let velocity = abs(remaining) > 1 ? velocityX / remaining : 0
            setSidebar(open: shouldOpen, initialVelocity: Double(min(3, max(0, velocity))))
        case .cancelled, .failed:
            if !sidebarMotion.isAnimating, sidebarMotion.dragProgress != nil {
                setSidebar(open: store.isSidebarOpen)
            }
        default:
            break
        }
    }
}

// 只在侧栏与转场修饰器内读取进度，避免手势每一帧触发根视图、列表与会话内容重建。
@Observable
private final class ClaudeSidebarMotion {
    var dragProgress: CGFloat?
    var targetOpen: Bool?
    var isAnimating: Bool = false
    @ObservationIgnored var generation: Int = 0

    func progress(isOpen: Bool) -> CGFloat {
        dragProgress ?? (isOpen ? 1 : 0)
    }

    func effectiveOpen(isOpen: Bool) -> Bool {
        targetOpen ?? isOpen
    }
}

private struct ClaudeSidebarInteractive: ViewModifier {
    let motion: ClaudeSidebarMotion
    let isOpen: Bool
    let activeWhenOpen: Bool

    func body(content: Content) -> some View {
        let open = motion.effectiveOpen(isOpen: isOpen)
        let active = activeWhenOpen ? open : !open
        content
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
    }
}

private struct ClaudeSidebarMainPaneAccessibility: ViewModifier {
    let motion: ClaudeSidebarMotion
    let isOpen: Bool

    func body(content: Content) -> some View {
        content.accessibilityHidden(motion.effectiveOpen(isOpen: isOpen))
    }
}

private struct ClaudeSidebarShadeLayer: ViewModifier {
    let motion: ClaudeSidebarMotion
    let isOpen: Bool

    func body(content: Content) -> some View {
        let progress = motion.progress(isOpen: isOpen)
        let shade = 0.14 * max(0, 1 - progress)
        content.opacity(Double(shade))
    }
}

private struct ClaudeSidebarPaneTransform: ViewModifier {
    let motion: ClaudeSidebarMotion
    let isOpen: Bool
    let sidebarWidth: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat

    func body(content: Content) -> some View {
        let progress = motion.progress(isOpen: isOpen)
        let sidebarOffset = sidebarWidth * progress
        let paneWash = 0.45 * max(0, (progress - 0.35) / 0.65)
        let edgeOpacity = min(1, max(0, progress * 3.5))

        content
            .overlay {
                ClaudePalette.canvas.opacity(paneWash)
                    .padding(.top, -topInset)
                    .padding(.bottom, -bottomInset)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .modifier(ClaudePaneEdgeShadow(
                opacity: Double(edgeOpacity),
                shadowStrength: 0.12,
                topInset: topInset,
                bottomInset: bottomInset
            ))
            .offset(x: sidebarOffset)
    }
}

// 只在转场视图读取位移，避免手势每一帧触发根视图及会话内容更新。
@Observable
private final class ClaudeReturnMotion {
    var offset: CGFloat = 0
    var isSettling: Bool = false
    var isPushing: Bool = false
    @ObservationIgnored private var pushWaiters: [CheckedContinuation<Void, Never>] = []

    func progress(in width: CGFloat) -> CGFloat {
        min(1, offset / max(1, width))
    }

    @MainActor
    func beginPush() {
        isPushing = true
    }

    @MainActor
    func endPush() {
        var finish = Transaction()
        finish.disablesAnimations = true
        withTransaction(finish) {
            isPushing = false
        }
        let waiters = pushWaiters
        pushWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    @MainActor
    func waitForPushIfNeeded() async {
        guard isPushing else { return }
        await withCheckedContinuation { continuation in
            if !isPushing {
                continuation.resume()
            } else {
                pushWaiters.append(continuation)
            }
        }
    }
}

private struct ClaudeReturnHitTesting: ViewModifier {
    let motion: ClaudeReturnMotion

    func body(content: Content) -> some View {
        content.allowsHitTesting(!motion.isSettling)
    }
}

/// 根页在被二级页覆盖时的压暗与轻微视差，不施加任何圆角裁剪或安全区改动。
private struct ClaudeRootReturnBackdrop: ViewModifier {
    let motion: ClaudeReturnMotion
    let width: CGFloat
    let isBehindFront: Bool
    let parallax: Bool

    func body(content: Content) -> some View {
        let progress = isBehindFront ? motion.progress(in: width) : 0
        content
            .overlay {
                if isBehindFront {
                    Color.black.opacity(0.11 * (1 - progress))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
            .offset(x: isBehindFront && parallax ? -width * 0.20 * (1 - progress) : 0)
    }
}

// 将 Code 页的裁剪固定在内容层，拖动时仅平移页面、改变独立阴影的透明度。
private struct CodePaneOutline: Shape {
    let topInset: CGFloat
    let bottomInset: CGFloat

    func path(in rect: CGRect) -> Path {
        let bounds = CGRect(x: rect.minX, y: rect.minY - topInset, width: rect.width,
                            height: rect.height + topInset + bottomInset)
        return RoundedRectangle(cornerRadius: ClaudePalette.paneCornerRadius, style: .continuous)
            .path(in: bounds)
    }
}

private struct ClaudeReturnTransform: ViewModifier {
    let isCodeSession: Bool
    let motion: ClaudeReturnMotion
    let width: CGFloat
    let isFront: Bool
    let isBehindFront: Bool
    let parallax: Bool
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0

    func body(content: Content) -> some View {
        let progress = motion.progress(in: width)
        let isSettling = motion.isSettling
        let isPushing = motion.isPushing
        let exitFade: CGFloat = isFront ? max(0, min(1, (1 - progress) / 0.14)) : 1
        let shadowStrength: CGFloat = isFront
            ? (isPushing ? 1 : (isSettling ? exitFade : (motion.offset > 0.5 ? min(1, motion.offset / 22) * exitFade : 0)))
            : 0
        let offsetX: CGFloat = if isFront {
            motion.offset
        } else if isBehindFront && parallax {
            -width * 0.20 * (1 - progress)
        } else {
            0
        }

        let page = content
            .overlay {
                if isBehindFront {
                    Color.black.opacity(0.11 * (1 - progress))
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }

        if isCodeSession {
            let outline = CodePaneOutline(topInset: topInset, bottomInset: bottomInset)
            page
                .clipShape(outline)
                .background {
                    outline.fill(ClaudePalette.canvas)
                        .shadow(color: .black.opacity(0.18), radius: 9, x: -3)
                        .opacity(Double(shadowStrength))
                        .allowsHitTesting(false)
                }
                .offset(x: offsetX)
        } else {
            page
                .modifier(ClaudePaneEdgeShadow(
                    opacity: Double(shadowStrength),
                    shadowStrength: 0.18,
                    topInset: topInset,
                    bottomInset: bottomInset
                ))
                .offset(x: offsetX)
        }
    }
}

/// 整页连同安全区一起裁剪，圆角不随返回进度缩小。
private struct ClaudePaneEdgeShadow: ViewModifier {
    let opacity: Double
    let shadowStrength: Double
    let topInset: CGFloat
    let bottomInset: CGFloat

    func body(content: Content) -> some View {
        let outline = RoundedRectangle(cornerRadius: ClaudePalette.paneCornerRadius, style: .continuous)
        content
            .mask {
                outline
                    .padding(.top, -topInset)
                    .padding(.bottom, -bottomInset)
            }
            .background {
                outline
                    .fill(ClaudePalette.canvas)
                    .shadow(color: .black.opacity(shadowStrength), radius: 9, x: -3)
                    .padding(.top, -topInset)
                    .padding(.bottom, -bottomInset)
                    .opacity(opacity)
                    .allowsHitTesting(false)
            }
    }
}

private struct ClaudeReturnAccessory: View {
    let motion: ClaudeReturnMotion
    let width: CGFloat
    let store: ClaudeChatStore
    let isConversation: Bool
    @Binding var filter: ClaudeSessionFilter
    @Binding var isSelecting: Bool

    var body: some View {
        ClaudeRecentConversationAccessory(
            store: store,
            isConversation: isConversation,
            progress: isConversation ? 1 - motion.progress(in: width) : 0,
            filter: $filter,
            isSelecting: $isSelecting
        )
        .offset(x: isConversation ? 0 : motion.offset)
        .allowsHitTesting(!(motion.isPushing || motion.isSettling) && motion.offset == 0)
    }
}

private struct ClaudeRecentConversationAccessory: View, Animatable {
    let store: ClaudeChatStore
    let isConversation: Bool
    var progress: CGFloat
    @Binding var filter: ClaudeSessionFilter
    @Binding var isSelecting: Bool

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                store.startNewChat(incognito: false)
            } label: {
                ClaudeGlyph.compose.sized(ClaudeGlyph.Size.control)
                    .foregroundStyle(ClaudePalette.composeInk)
                    .offset(x: 1)
                    .frame(width: 46, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建会话")
            .accessibilityHidden(!isConversation)
            .frame(width: 54 * progress, height: 44, alignment: .trailing)
            .offset(x: -8 * progress)
            .clipped()
            .opacity(Double(progress))
            .allowsHitTesting(isConversation)

            Menu {
                if isConversation {
                    ClaudeSessionMenu(store: store, session: store.activeSession, sharesConversation: true)
                } else {
                    Button("选择会话", image: .claudeIconSelectSession) {
                        isSelecting = true
                        ClaudeHaptics.impact()
                    }
                    Divider()
                    Picker("会话", selection: $filter) {
                        ForEach(ClaudeSessionFilter.allCases, id: \.self) { filter in
                            Label(filter.rawValue, image: filter.icon).tag(filter)
                        }
                    }
                }
            } label: {
                ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                    .foregroundStyle(ClaudePalette.moreInk)
                    .offset(x: (2.0 / 3) * progress)
                    .frame(width: 44 + 2 * progress, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .menuOrder(.fixed)
            .tint(ClaudePalette.ink)
            .accessibilityLabel(isConversation ? "更多对话操作" : "会话操作")
        }
        .claudeJoinedCapsule()
        .frame(height: 48)
        .padding(.top, -2)
        .padding(.trailing, 20)
    }
}

private struct ClaudeSidebarReveal: ViewModifier {
    let motion: ClaudeSidebarMotion
    let isOpen: Bool
    let sidebarWidth: CGFloat

    func body(content: Content) -> some View {
        // 保持侧栏恒定 opacity = 1（避免 CoreAnimation 的 allowsGroupOpacity 整页离屏合成），
        // 改用轻盈视差位移与上层单色压暗层过渡，彻底消除侧栏呼出首帧卡顿。
        let progress = motion.progress(isOpen: isOpen)
        content.offset(x: -24 * max(0, 1 - progress))
    }
}

// 在识别开始前区分方向，纵向列表、文本编辑和可横滚的代码块保留原生手势。
private struct ClaudePagePan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    var canBegin: () -> Bool = { true }
    let update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        context.coordinator.canBegin = canBegin
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = enabled
        context.coordinator.canBegin = canBegin
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        if pan.state == .began {
            context.coordinator.startOffsetX = max(0, pan.translation(in: pan.view?.window).x)
        }
        Self.report(pan, startOffset: context.coordinator.startOffsetX, to: update)
        if pan.state == .ended || pan.state == .cancelled || pan.state == .failed {
            context.coordinator.startOffsetX = 0
        }
    }

    static func report(_ pan: UIPanGestureRecognizer, startOffset: CGFloat = 0, to update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void) {
        let rawX = pan.translation(in: pan.view?.window).x
        let x = max(0, rawX - startOffset)
        let projected = x + pan.velocity(in: pan.view?.window).x * 0.15
        switch pan.state {
        case .began, .changed: update(x, projected, .changed)
        case .ended, .cancelled, .failed: update(x, projected, pan.state)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var worksAlongsideVerticalScroll = false
        var canBegin: () -> Bool = { true }
        var startOffsetX: CGFloat = 0
        weak var scope: UIView?
        weak var activeVerticalScrollView: UIScrollView?
        private func isInsidePushedNavigationStack(from view: UIView?) -> Bool {
            var responder: UIResponder? = view
            while let current = responder {
                if let nav = current as? UINavigationController, nav.viewControllers.count > 1 {
                    return true
                }
                responder = current.next
            }
            return false
        }

        func cancelConcurrentVerticalScroll() {
            guard let scroll = activeVerticalScrollView, scroll.isScrollEnabled else { return }
            activeVerticalScrollView = nil
            scroll.isScrollEnabled = false
            scroll.isScrollEnabled = true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard canBegin() else { return false }
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            let translation = pan.translation(in: pan.view)
            let movingRight = (velocity.x > 40 || translation.x > 8) && velocity.x >= 0
            guard movingRight && velocity.x >= abs(velocity.y) * 1.5 else { return false }
            if translation != .zero, translation.x <= 0 || abs(translation.x) < abs(translation.y) * 1.25 { return false }
            activeVerticalScrollView = nil
            if let hit = pan.view?.hitTest(pan.location(in: pan.view), with: nil) {
                if isInsidePushedNavigationStack(from: hit) { return false }
                var current: UIView? = hit
                while let view = current {
                    if let scroll = view as? UIScrollView {
                        if scroll.isDecelerating { return false }
                        if scroll.isDragging {
                            if !worksAlongsideVerticalScroll { return false }
                            let verticalTravel = abs(scroll.panGestureRecognizer.translation(in: scroll).y)
                            if verticalTravel > 10 { return false }
                        }
                        if worksAlongsideVerticalScroll, scroll.contentSize.width <= scroll.bounds.width + 1 {
                            activeVerticalScrollView = scroll
                        }
                    }
                    if view === pan.view { break }
                    current = view.superview
                }
            }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard canBegin() else { return false }
            if let scope {
                guard scope.bounds.contains(touch.location(in: scope)) else { return false }
                var responder: UIResponder? = scope
                while let current = responder {
                    if let host = current as? UIViewController {
                        guard host.presentedViewController == nil,
                              touch.view?.isDescendant(of: host.view) == true else { return false }
                        break
                    }
                    responder = current.next
                }
            }
            if isInsidePushedNavigationStack(from: touch.view) { return false }
            var view = touch.view
            while let current = view {
                if current is UITextField { return false }
                if let text = current as? UITextView, text.isEditable { return false }
                if let scroll = current as? UIScrollView,
                   scroll.isScrollEnabled && scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                if current === recognizer.view { break }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            guard worksAlongsideVerticalScroll, let scroll = other.view as? UIScrollView,
                  other === scroll.panGestureRecognizer else { return false }
            return scroll.contentSize.width <= scroll.bounds.width + 1
        }
    }
}

private struct ClaudeCodePagePan: UIViewRepresentable {
    let enabled: Bool
    var canBegin: () -> Bool = { true }
    let update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onPan = update
        anchor.pan.isEnabled = enabled
        anchor.rules.canBegin = canBegin
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.pan.view?.removeGestureRecognizer(anchor.pan)
    }

    final class Anchor: UIView {
        var onPan: ((CGFloat, CGFloat, UIGestureRecognizer.State) -> Void)?
        let rules = ClaudePagePan.Coordinator()
        lazy var pan: UIPanGestureRecognizer = {
            let gesture = UIPanGestureRecognizer(target: self, action: #selector(reportPan(_:)))
            gesture.maximumNumberOfTouches = 1
            gesture.cancelsTouchesInView = false
            rules.worksAlongsideVerticalScroll = true
            rules.scope = self
            gesture.delegate = rules
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard pan.view !== window else { return }
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        @objc private func reportPan(_ gesture: UIPanGestureRecognizer) {
            if gesture.state == .began {
                rules.cancelConcurrentVerticalScroll()
                rules.startOffsetX = max(0, gesture.translation(in: gesture.view?.window).x)
            }
            if let onPan { ClaudePagePan.report(gesture, startOffset: rules.startOffsetX, to: onPan) }
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                rules.startOffsetX = 0
            }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}

/// 侧边栏展开时的全屏左滑收起手势：挂在当前窗口上，让侧边栏本体及右侧露出区域任意位置都能跟手左滑收起，
/// 同时自动避让弹窗（presentedViewController）、输入框、横向滚动条与正在进行的纵向滚动。
private struct ClaudeSidebarClosePan: UIViewRepresentable {
    let enabled: Bool
    var canBegin: () -> Bool = { true }
    let update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onPan = update
        anchor.pan.isEnabled = enabled
        anchor.rules.canBegin = canBegin
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.pan.view?.removeGestureRecognizer(anchor.pan)
    }

    final class Rules: NSObject, UIGestureRecognizerDelegate {
        var canBegin: () -> Bool = { true }
        var startOffsetX: CGFloat = 0
        weak var scope: UIView?
        weak var activeVerticalScrollView: UIScrollView?

        func cancelConcurrentVerticalScroll() {
            guard let scroll = activeVerticalScrollView, scroll.isScrollEnabled else { return }
            activeVerticalScrollView = nil
            scroll.isScrollEnabled = false
            scroll.isScrollEnabled = true
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard canBegin() else { return false }
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let hostView = pan.view
            let velocity = pan.velocity(in: hostView)
            let translation = pan.translation(in: hostView)
            // 响应明确向左的横向滑动（同时支持轻快一划与慢速跟手推回）
            let movingLeft = (velocity.x < -45 || translation.x < -10) && velocity.x <= 0
            guard movingLeft && abs(velocity.x) >= abs(velocity.y) * 1.5 else { return false }
            if translation != .zero {
                guard translation.x < 0, abs(translation.x) >= abs(translation.y) * 1.25 else { return false }
            }
            activeVerticalScrollView = nil
            if let hit = hostView?.hitTest(pan.location(in: hostView), with: nil) {
                var current: UIView? = hit
                while let view = current {
                    if let scroll = view as? UIScrollView {
                        if scroll.isDecelerating { return false }
                        if scroll.isDragging {
                            let verticalTravel = abs(scroll.panGestureRecognizer.translation(in: scroll).y)
                            if verticalTravel > 10 { return false }
                        }
                        if scroll.contentSize.width <= scroll.bounds.width + 1 {
                            activeVerticalScrollView = scroll
                        }
                    }
                    if view === hostView { break }
                    current = view.superview
                }
            }
            return true
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard canBegin() else { return false }
            if let scope {
                guard scope.bounds.contains(touch.location(in: scope)) else { return false }
                var responder: UIResponder? = scope
                while let current = responder {
                    if let host = current as? UIViewController {
                        guard host.presentedViewController == nil,
                              touch.view?.isDescendant(of: host.view) == true else { return false }
                        break
                    }
                    responder = current.next
                }
            }
            var view = touch.view
            while let current = view {
                if current is UITextField { return false }
                if let text = current as? UITextView, text.isEditable { return false }
                if let scroll = current as? UIScrollView,
                   scroll.isScrollEnabled && scroll.contentSize.width > scroll.bounds.width + 1 { return false }
                if current === recognizer.view { break }
                view = current.superview
            }
            return true
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            guard let scroll = other.view as? UIScrollView,
                  other === scroll.panGestureRecognizer else { return false }
            return scroll.contentSize.width <= scroll.bounds.width + 1
        }
    }

    final class Anchor: UIView {
        var onPan: ((CGFloat, CGFloat, UIGestureRecognizer.State) -> Void)?
        let rules = Rules()
        lazy var pan: UIPanGestureRecognizer = {
            let gesture = UIPanGestureRecognizer(target: self, action: #selector(reportPan(_:)))
            gesture.maximumNumberOfTouches = 1
            gesture.cancelsTouchesInView = true
            rules.scope = self
            gesture.delegate = rules
            return gesture
        }()

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard pan.view !== window else { return }
            pan.view?.removeGestureRecognizer(pan)
            window?.addGestureRecognizer(pan)
        }

        @objc private func reportPan(_ gesture: UIPanGestureRecognizer) {
            let hostView = gesture.view?.window ?? gesture.view
            if gesture.state == .began {
                rules.cancelConcurrentVerticalScroll()
                rules.startOffsetX = gesture.translation(in: hostView).x
            }
            let deltaX = gesture.translation(in: hostView).x - rules.startOffsetX
            let velocityX = gesture.velocity(in: hostView).x
            onPan?(deltaX, velocityX, gesture.state)
            if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
                rules.startOffsetX = 0
            }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}

/// 纯 UIKit 底层触摸拦截层：精准覆盖底栏本体及整个底部安全区（`.safeAreaBar` 之外的底部区域），
/// 彻底阻断点击穿透到底层 ScrollView 会话行，同时不影响上层 `.safeAreaBar` 中 Dock 的点击与拖滑。
private struct DockTouchShieldView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = TouchShieldUIView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.isUserInteractionEnabled = true
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class TouchShieldUIView: UIView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            bounds.contains(point) ? self : nil
        }
    }
}

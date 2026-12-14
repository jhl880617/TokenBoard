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

    @State private var dragProgress: CGFloat?
    @State private var isClosingSidebarForNavigation = false
    @Environment(\.claudeSplashVisible) private var splashVisible
    @State private var handledStartupFocus = false
    @State private var isPushing = false
    @State private var debugPreviewPath: String?
    @State private var returnMotion = ClaudeReturnMotion()
    @State private var isSettlingReturn = false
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
    @State private var dockBarVisualHeight: CGFloat = 0
    @State private var codeSessionReturnStack: [String] = []
    @State private var safeAreaCompensation = EdgeInsets()
    @State private var windowSafeAreaInsets = EdgeInsets()
    @Namespace private var dockSelectionNamespace
    @GestureState private var isTrackingDrag = false
    @AppStorage(ClaudeDockTab.orderPreferenceKey) private var dockTabOrderRaw = ClaudeDockTab.defaultOrderRaw
    @AppStorage(ClaudeDockTab.hiddenPreferenceKey) private var dockHiddenTabsRaw = ""

    private var visibleDockTabs: [ClaudeDockTab] {
        ClaudeDockTab.visibleTabs(orderRaw: dockTabOrderRaw, hiddenRaw: dockHiddenTabsRaw)
    }


    private let viewportSpace = "claudeSidebarViewport"

    var body: some View {
        @Bindable var store = store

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
        .sheet(isPresented: Binding(
            get: { debugPreviewPath != nil },
            set: { if !$0 { debugPreviewPath = nil } }
        )) {
            MacFilePreviewSheet(path: debugPreviewPath ?? NSHomeDirectory())
        }
        .onChange(of: isTrackingDrag) { _, isTracking in
            // 触摸被系统中断时回到已确认的开合位置；延后一拍避免抢在 DragGesture.onEnded 前把侧栏弹回。
            guard store.isSidebarOpen, !isTracking, dragProgress != nil else { return }
            Task { @MainActor in
                await Task.yield()
                if store.isSidebarOpen, !isTrackingDrag, dragProgress != nil {
                    setSidebar(open: store.isSidebarOpen)
                }
            }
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
        .onAppear {
            store.bootstrap()
            resolveOnboarding()
            #if DEBUG
            // 验收用：直接停在第 N% 的抽屉进度，检查跟手中途的布局与是否有重影。
            let args = ProcessInfo.processInfo.arguments
            if let idx = args.firstIndex(of: "--claude-drag-progress"),
               idx + 1 < args.count,
               let value = Double(args[idx + 1]) {
                dragProgress = min(1, max(0, value))
            }
            if args.contains("--claude-project-editor") {
                store.projectEditor = ClaudeProjectEditorRequest(project: nil)
            }
            if args.contains("--claude-code-demo") || args.contains("--claude-code-empty-demo")
                || args.contains("--claude-code-live") || args.contains("--claude-code-live-home") {
                store.mode = .code
            }
            if args.contains("--claude-usage-demo") || args.contains("--claude-usage-live-proof") {
                store.mode = .usage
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
                .presentationCornerRadius(36)
                .presentationDragIndicator(.hidden)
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
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(44)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.canvas)
        }
        .alert("重命名", item: $store.sessionToRename) { session in
            TextField("会话名称", text: $store.renameDraft)
            Button("取消", role: .cancel) {}
            Button("保存") { store.renameSession(session) }
                .disabled(store.renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .alert("删除会话？", item: $store.sessionToDelete) { session in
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
        .alert("删除项目？", item: $store.projectToDelete) { project in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                store.deleteProject(project.id)
                if store.mode.projectID == project.id {
                    withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) {
                        store.mode = .projects
                    }
                }
            }
        } message: { _ in
            Text("项目中的会话将返回最近列表。")
        }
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
            if oldMode.codeSessionID != nil && newMode.codeSessionID == nil {
                codeSessionReturnStack.removeAll()
                codeStore.leaveSession()
            }
            if newMode != .usage {
                usageDockVisibility.reset()
            }
        }
        .onChange(of: dockHiddenTabsRaw) { _, _ in
            ensureVisibleDockTab()
        }
        .onAppear {
            ensureVisibleDockTab()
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
                topInset: topInset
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
            .environment(\.claudeNavigationSafeAreaCompensation, safeAreaCompensation)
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

    private var bottomDockBar: some View {
        HStack(spacing: 0) {
            ForEach(visibleDockTabs) { tab in
                let isSelected = store.mode.dockTab == tab
                Button {
                    selectDockTab(tab)
                } label: {
                    ZStack {
                        if isSelected {
                            Capsule(style: .continuous)
                                .fill(ClaudePalette.composerPlusFill)
                                .frame(width: 76, height: 44)
                                .matchedGeometryEffect(id: "dock.selection", in: dockSelectionNamespace)
                        }
                        dockIcon(for: tab, selected: isSelected)
                            .scaleEffect(isSelected ? 1.0 : 0.93)
                    }
                    .frame(width: 80, height: 46)
                    .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.35).onEnded { _ in
                        guard tab == .chat || tab == .projects else { return }
                        ClaudeHaptics.impact()
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            dockMenuTab = tab
                        }
                    }
                )
                .frame(maxWidth: .infinity)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if abs(dockBarVisualHeight - height) > 0.5 { dockBarVisualHeight = height }
        }
        .padding(.bottom, -6)
        .background(ClaudePalette.canvas.ignoresSafeArea(edges: .bottom))
    }

    @ViewBuilder
    private func dockIcon(for tab: ClaudeDockTab, selected: Bool) -> some View {
        let color = selected ? ClaudePalette.ink : ClaudePalette.mutedInk.opacity(0.68)
        Image(tab.dockAssetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: 26, height: 26)
            .foregroundStyle(color)
    }

    private func selectDockTab(_ tab: ClaudeDockTab) {
        if dockMenuTab != nil {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
                dockMenuTab = nil
            }
        }
        ClaudeHaptics.impact()
        isComposerFocused = false
        isProjectSearching = false
        isCodeSearching = false
        codeSessionReturnStack.removeAll()
        store.returnPage = nil
        if store.mode != tab.rootMode {
            withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.84)) {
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
        let availableWidth = max(1, viewportWidth - 32)
        let tabCenterX = 16 + availableWidth * (CGFloat(tabIndex) + 0.5) / CGFloat(tabCount)
        let leadingPadding = min(max(16, tabCenterX - 42), max(16, viewportWidth - menuWidth - 16))

        ZStack(alignment: .bottomLeading) {
            Color.black.opacity(0.08)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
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
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.18)) {
            dockMenuTab = nil
        }
        action()
    }

    private func pushPage(_ action: () -> Void) {
        guard !isPushing, !isSettlingReturn else { return }
        isPushing = true
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.3), completionCriteria: .removed) {
            action()
        } completion: { isPushing = false }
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

    private var pageStack: [ClaudeReplicaMode] {
        var pages = [store.mode]
        if let parent = returnDestination {
            pages.insert(parent, at: 0)
            if case .project(_, fromList: true) = parent { pages.insert(.projects, at: 0) }
        }
        return pages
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
        alongside action: () -> Void = {},
        completion: @escaping () -> Void = {}
    ) {
        if feedback && store.isSidebarOpen != open {
            ClaudeHaptics.impact()
        }
        if open {
            isComposerFocused = false
            isProjectSearching = false
            isCodeSearching = false
            dockMenuTab = nil
        }
        let animation: Animation? = reduceMotion ? nil : .interpolatingSpring(
            duration: 0.22, bounce: 0, initialVelocity: initialVelocity
        )
        withAnimation(animation, completionCriteria: .removed) {
            action()
            store.isSidebarOpen = open
            dragProgress = nil
        } completion: {
            completion()
        }
    }

    private var viewport: some View {
        GeometryReader { geo in
            let viewportWidth = geo.size.width
            let sidebarWidth = viewportWidth * 0.762
            let effectiveTopInset = max(geo.safeAreaInsets.top, windowSafeAreaInsets.top)
            let effectiveBottomInset = max(geo.safeAreaInsets.bottom, windowSafeAreaInsets.bottom)
            let effectiveInsets = EdgeInsets(
                top: effectiveTopInset,
                leading: geo.safeAreaInsets.leading,
                bottom: effectiveBottomInset,
                trailing: geo.safeAreaInsets.trailing
            )
            let progress = dragProgress ?? (store.isSidebarOpen ? 1 : 0)
            let sidebarOffset = sidebarWidth * progress
            let sidebarShade = 0.33 * (1 - max(0, (progress - 0.52) / 0.48))
            let paneWash = 0.60 * max(0, (progress - 0.45) / 0.55)
            let paneShape = RoundedRectangle(cornerRadius: ClaudePalette.paneCornerRadius, style: .continuous)
            let chatFromRecent = store.mode == .chat && store.returnPage == .recent
            let usesSharedConversationControls = chatFromRecent &&
                (store.activeSessionId != nil || !store.messages.isEmpty)

            ZStack(alignment: .leading) {
                ClaudePalette.canvas.ignoresSafeArea()

                // 放在未加任何安全区补偿的根 ZStack 内，稳定测量 SwiftUI 实际安全区是否塌缩。
                ClaudeWindowSafeAreaReader { compensation, winInsets in
                    if abs(safeAreaCompensation.top - compensation.top) > 0.5 ||
                       abs(safeAreaCompensation.bottom - compensation.bottom) > 0.5 {
                        safeAreaCompensation = compensation
                    }
                    if abs(windowSafeAreaInsets.top - winInsets.top) > 0.5 ||
                       abs(windowSafeAreaInsets.bottom - winInsets.bottom) > 0.5 {
                        windowSafeAreaInsets = winInsets
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                ZStack(alignment: .leading) {
                    ClaudePalette.sidebar.ignoresSafeArea()
                    ClaudeSidebarView(store: store, onNavigate: closeSidebarAndNavigate)
                    .safeAreaPadding(.top, safeAreaCompensation.top)
                    .safeAreaPadding(.bottom, safeAreaCompensation.bottom)
                    .frame(width: sidebarWidth)
                    Color.black.opacity(sidebarShade)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .modifier(ClaudeSidebarReveal(offset: sidebarOffset))
                .allowsHitTesting(store.isSidebarOpen)
                .accessibilityHidden(!store.isSidebarOpen)

                pageLayers(
                    viewportWidth: viewportWidth, insets: effectiveInsets, progress: progress,
                    chatFromRecent: chatFromRecent, usesSharedConversationControls: usesSharedConversationControls
                )
                    .safeAreaPadding(.top, store.mode == .usage ? 0 : safeAreaCompensation.top)
                    .safeAreaPadding(.bottom, safeAreaCompensation.bottom)
                    .frame(width: viewportWidth)
                    .frame(maxHeight: .infinity)
                    .modifier(ClaudePaneCornerMask(
                        progress: progress,
                        topInset: effectiveTopInset,
                        bottomInset: effectiveBottomInset
                    ))
                    .overlay(alignment: .bottomLeading) {
                        if let menuTab = dockMenuTab {
                            dockQuickMenuOverlay(for: menuTab, viewportWidth: viewportWidth)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if usesSharedConversationControls || (store.mode == .recent && !selectingRecent) {
                            ClaudeReturnAccessory(
                                motion: returnMotion,
                                width: viewportWidth,
                                store: store,
                                isConversation: usesSharedConversationControls,
                                isTransitioning: isPushing || isSettlingReturn,
                                filter: $recentFilter,
                                isSelecting: $selectingRecent
                            )
                            .padding(.top, safeAreaCompensation.top)
                        }
                    }
                    .accessibilityHidden(store.isSidebarOpen)
                    .overlay {
                        paneShape.fill(ClaudePalette.canvas.opacity(paneWash))
                            .padding(.top, -effectiveTopInset)
                            .padding(.bottom, -effectiveBottomInset)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                    .gesture(pagePan(viewportWidth: viewportWidth, sidebarWidth: sidebarWidth))
                    .background {
                        if store.mode.codeSessionID != nil {
                            ClaudeCodePagePan(
                                enabled: !store.isSidebarOpen && !isSettlingReturn && !isPushing,
                                update: pagePan(viewportWidth: viewportWidth, sidebarWidth: sidebarWidth).update
                            )
                        }
                    }
                    .overlay {
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(
                                sidebarDrag(width: sidebarWidth, startsOpen: true)
                                    .exclusively(before: TapGesture().onEnded { setSidebar(open: false, feedback: true) })
                            )
                            .allowsHitTesting(store.isSidebarOpen)
                    }
                    .allowsHitTesting(!isClosingSidebarForNavigation && !isSettlingReturn)
                    .geometryGroup()
                    .offset(x: sidebarOffset)
            }
            .coordinateSpace(name: viewportSpace)
        }
    }

    private func pageLayers(viewportWidth: CGFloat, insets: EdgeInsets, progress: CGFloat,
                            chatFromRecent: Bool, usesSharedConversationControls: Bool) -> some View {
        ZStack {
            if let rootPage = pageStack.first {
                let rootIsFront = pageStack.count == 1
                ZStack {
                    mainPane(page: rootPage, width: viewportWidth, topInset: insets.top,
                             usesSharedConversationControls: rootIsFront && usesSharedConversationControls)
                        .id(rootPage)
                        .transition(.opacity)
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if showsDock(for: rootPage) {
                        bottomDockBar
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: usageDockVisibility.hasActiveSubpage)
                .environment(\.boardBottomBarHeight, showsDock(for: rootPage) ? dockBarVisualHeight : 0)
                .frame(width: viewportWidth)
                .frame(maxHeight: .infinity)
                .background(ClaudePalette.canvas.ignoresSafeArea())
                .modifier(ClaudeReturnTransform(
                    motion: returnMotion,
                    width: viewportWidth,
                    sidebarProgress: progress,
                    isFront: rootIsFront,
                    parallax: (chatFromRecent && rootPage == .recent) || rootPage == .code,
                    movesWithReturn: false
                ))
                .allowsHitTesting(rootIsFront)
                .accessibilityHidden(!rootIsFront)
                .zIndex(0)
            }

            ForEach(Array(pageStack.dropFirst().enumerated()), id: \.element) { offset, page in
                let index = offset + 1
                let front = index == pageStack.count - 1
                mainPane(page: page, width: viewportWidth, topInset: insets.top,
                         usesSharedConversationControls: front && usesSharedConversationControls)
                    .frame(width: viewportWidth)
                    .frame(maxHeight: .infinity)
                    .background(ClaudePalette.canvas.ignoresSafeArea())
                    .modifier(ClaudeReturnTransform(
                        motion: returnMotion,
                        width: viewportWidth,
                        sidebarProgress: progress,
                        isFront: front,
                        isPushing: isPushing,
                        parallax: false,
                        movesWithReturn: true,
                        topInset: insets.top,
                        bottomInset: insets.bottom
                    ))
                    .allowsHitTesting(front)
                    .accessibilityHidden(!front)
                    .transition(.move(edge: .trailing))
                    .zIndex(Double(index))
            }
        }
    }

    private func pagePan(viewportWidth: CGFloat, sidebarWidth: CGFloat) -> ClaudePagePan {
        ClaudePagePan(
            enabled: store.mode.codeSessionID == nil && !store.isSidebarOpen && !isSettlingReturn && !isPushing
        ) { translation, projected, phase in
            guard !isSettlingReturn else { return }
            if let destination = returnDestination {
                returnMotion.offset = min(viewportWidth, max(0, translation))
                if phase != .changed {
                    let completed = phase == .ended && projected >= viewportWidth * 0.31
                    settleReturn(to: completed ? destination : nil, width: viewportWidth, projectedOffset: projected)
                }
            } else {
                dragProgress = min(1, max(0, translation / sidebarWidth))
                if phase != .changed {
                    setSidebar(open: phase == .ended && projected >= sidebarWidth * 0.32)
                }
            }
        }
    }

    private func returnByButton(width: CGFloat) {
        guard let destination = returnDestination, !isSettlingReturn else { return }
        ClaudeHaptics.impact()
        settleReturn(to: destination, width: width)
    }

    private func settleReturn(to destination: ClaudeReplicaMode?, width: CGFloat, projectedOffset: CGFloat? = nil) {
        guard !isSettlingReturn else { return }
        let offset = returnMotion.offset
        let target: CGFloat = destination == nil ? 0 : width
        let animation: Animation?
        if reduceMotion || abs(target - offset) < 1 {
            animation = nil
        } else if destination == nil {
            let velocity = ((projectedOffset ?? offset) - offset) / 0.15
            let relativeVelocity = Double(max(-3, min(3, velocity / (target - offset))))
            animation = .interpolatingSpring(mass: 1, stiffness: 400, damping: 40, initialVelocity: relativeVelocity)
        } else {
            animation = .smooth(duration: 0.26)
        }
        isSettlingReturn = true
        if destination != nil { isComposerFocused = false }
        withAnimation(animation, completionCriteria: .removed) {
            returnMotion.offset = target
        } completion: {
            withAnimation(nil) {
                if let destination {
                    if store.mode.codeSessionID != nil, destination.codeSessionID == nil {
                        codeSessionReturnStack.removeAll()
                        codeStore.leaveSession()
                    } else if destination.codeSessionID != nil, !codeSessionReturnStack.isEmpty {
                        codeSessionReturnStack.removeLast()
                    }
                    store.returnPage = nil
                    store.mode = destination
                }
                returnMotion.offset = 0
                isSettlingReturn = false
            }
        }
    }

    private func sidebarDrag(width: CGFloat, startsOpen: Bool) -> some Gesture {
        let startProgress: CGFloat = startsOpen ? 1 : 0
        let threshold: CGFloat = startsOpen ? 0.68 : 0.32
        let distance = max(1, width)

        // 用固定视口坐标读取位移，避免面板移动反过来影响手势读数。
        return DragGesture(minimumDistance: 8, coordinateSpace: .named(viewportSpace))
            .updating($isTrackingDrag) { _, isTracking, _ in
                isTracking = true
            }
            .onChanged { value in
                let x = value.translation.width
                let isHorizontal = abs(x) > abs(value.translation.height)
                let isMovingTowardDrawer = startsOpen ? x < 0 : x > 0
                guard dragProgress != nil || (isHorizontal && isMovingTowardDrawer) else { return }
                dragProgress = min(1, max(0, startProgress + x / distance))
            }
            .onEnded { value in
                guard let dragProgress else { return }
                let projectedProgress = startProgress + value.predictedEndTranslation.width / distance
                let shouldOpen = projectedProgress >= threshold
                let targetProgress: CGFloat = shouldOpen ? 1 : 0
                let remaining = (targetProgress - dragProgress) * distance
                let velocity = abs(remaining) > 1 ? value.velocity.width / remaining : 0
                setSidebar(open: shouldOpen, initialVelocity: Double(min(3, max(0, velocity))))
            }
    }
}

// 只在转场视图读取位移，避免手势每一帧触发根视图及会话内容更新。
@Observable
private final class ClaudeReturnMotion {
    var offset: CGFloat = 0

    func progress(in width: CGFloat) -> CGFloat {
        min(1, offset / max(1, width))
    }
}

private struct ClaudeReturnTransform: ViewModifier {
    let motion: ClaudeReturnMotion
    let width: CGFloat
    let sidebarProgress: CGFloat
    let isFront: Bool
    var isPushing: Bool = false
    let parallax: Bool
    let movesWithReturn: Bool
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0

    func body(content: Content) -> some View {
        let shadedContent = content.overlay {
            if !isFront {
                Color.black.opacity(0.11 * (1 - motion.progress(in: width)))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
        }
        if movesWithReturn {
            shadedContent
                .modifier(ClaudeReturnCornerMask(
                    offset: isFront ? motion.offset : 0,
                    sidebarProgress: isFront ? sidebarProgress : 0,
                    forceActive: isFront && isPushing,
                    topInset: topInset,
                    bottomInset: bottomInset
                ))
                .offset(x: isFront ? motion.offset : 0)
        } else {
            shadedContent.offset(x: !isFront && parallax ? -width * 0.20 * (1 - motion.progress(in: width)) : 0)
        }
    }
}

/// 逐帧插值驱动主面板圆角与阴影，避免点按开合侧边栏时圆角在滑动中途 0↔56 变形。
private struct ClaudePaneCornerMask: AnimatableModifier {
    var progress: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let active = progress > 0.001
        content
            .mask {
                RoundedRectangle(
                    cornerRadius: active ? ClaudePalette.paneCornerRadius : 0,
                    style: .continuous
                )
                .padding(.top, -topInset)
                .padding(.bottom, -bottomInset)
            }
            .shadow(color: .black.opacity(0.05 * progress), radius: active ? 10 : 0, x: -4)
    }
}

/// 逐帧插值驱动前景页返回/推入时的圆角与阴影，确保取消回弹、点返回键与 Push 转场全程保持连续圆角。
private struct ClaudeReturnCornerMask: AnimatableModifier {
    var offset: CGFloat
    var sidebarProgress: CGFloat
    let forceActive: Bool
    let topInset: CGFloat
    let bottomInset: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(offset, sidebarProgress) }
        set {
            offset = newValue.first
            sidebarProgress = newValue.second
        }
    }

    func body(content: Content) -> some View {
        let active = forceActive || offset > 0.5 || sidebarProgress > 0.001
        let shadowStrength = forceActive ? 1 : (offset > 0.5 ? min(1, offset / 22) : 0)
        // 只给轮廓绘制阴影，拖动时无需逐帧从整个对话（含玻璃和长文本）计算阴影。
        let outline = RoundedRectangle(
            cornerRadius: active ? ClaudePalette.paneCornerRadius : 0, style: .continuous
        )
        content
            .mask { outline.padding(.top, -topInset).padding(.bottom, -bottomInset) }
            .background {
                outline.fill(ClaudePalette.canvas)
                    .shadow(
                        color: .black.opacity(active ? max(0.05 * sidebarProgress, 0.22 * shadowStrength) : 0),
                        radius: active ? 10 : 0,
                        x: -4
                    )
                    .padding(.top, -topInset)
                    .padding(.bottom, -bottomInset)
                    .allowsHitTesting(false)
            }
    }
}

private struct ClaudeReturnAccessory: View {
    let motion: ClaudeReturnMotion
    let width: CGFloat
    let store: ClaudeChatStore
    let isConversation: Bool
    let isTransitioning: Bool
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
        .allowsHitTesting(!isTransitioning && motion.offset == 0)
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
        .padding(.top, 2)
        .padding(.trailing, 20)
    }
}

private struct ClaudeSidebarReveal: AnimatableModifier {
    var offset: CGFloat

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(Double(min(1, max(0, offset / ClaudePalette.sidebarFadeDistance))))
    }
}

// 在识别开始前区分方向，纵向列表、文本编辑和可横滚的代码块保留原生手势。
private struct ClaudePagePan: UIGestureRecognizerRepresentable {
    let enabled: Bool
    let update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = context.coordinator
        return pan
    }

    func updateUIGestureRecognizer(_ pan: UIPanGestureRecognizer, context: Context) {
        pan.isEnabled = enabled
    }

    func handleUIGestureRecognizerAction(_ pan: UIPanGestureRecognizer, context: Context) {
        Self.report(pan, to: update)
    }

    static func report(_ pan: UIPanGestureRecognizer, to update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void) {
        let x = pan.translation(in: pan.view?.window).x
        let projected = x + pan.velocity(in: pan.view?.window).x * 0.15
        switch pan.state {
        case .began, .changed: update(x, projected, .changed)
        case .ended, .cancelled, .failed: update(x, projected, pan.state)
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var worksAlongsideVerticalScroll = false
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
            guard let pan = recognizer as? UIPanGestureRecognizer else { return false }
            let velocity = pan.velocity(in: pan.view)
            let translation = pan.translation(in: pan.view)
            guard velocity.x > 75 && velocity.x > abs(velocity.y) * 2.0 else { return false }
            if translation != .zero, abs(translation.x) < abs(translation.y) * 1.25 { return false }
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
    let update: (CGFloat, CGFloat, UIGestureRecognizer.State) -> Void

    func makeUIView(context: Context) -> Anchor { Anchor() }

    func updateUIView(_ anchor: Anchor, context: Context) {
        anchor.onPan = update
        anchor.pan.isEnabled = enabled
    }

    static func dismantleUIView(_ anchor: Anchor, coordinator: ()) {
        anchor.pan.view?.removeGestureRecognizer(anchor.pan)
    }

    final class Anchor: UIView {
        var onPan: ((CGFloat, CGFloat, UIGestureRecognizer.State) -> Void)?
        private let rules = ClaudePagePan.Coordinator()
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
            }
            if let onPan { ClaudePagePan.report(gesture, to: onPan) }
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}

/// 通过 UIKit 真实 window 安全区检测根容器上下安全区塌缩并异步回填补偿，避免在 GeometryReader 内同步读取全局坐标。
private struct ClaudeWindowSafeAreaReader: UIViewRepresentable {
    let onUpdate: (EdgeInsets, EdgeInsets) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onUpdate = onUpdate
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onUpdate = onUpdate
        view.scheduleReport()
    }

    final class ProbeView: UIView {
        var onUpdate: ((EdgeInsets, EdgeInsets) -> Void)?
        private var lastCompensation = EdgeInsets()
        private var lastWindowInsets = EdgeInsets()
        private var hasReported = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            scheduleReport()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            scheduleReport()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            scheduleReport()
        }

        func scheduleReport() {
            DispatchQueue.main.async { [weak self] in
                self?.reportIfNeeded()
            }
        }

        private func reportIfNeeded() {
            guard let window, bounds.height > 1 else { return }
            let winInsets = window.safeAreaInsets
            let statusBarTop = window.windowScene?.statusBarManager?.statusBarFrame.height ?? 0
            let isPortrait = window.bounds.height > window.bounds.width
            let minPortraitTop: CGFloat = {
                guard isPortrait else { return 0 }
                let w = round(window.bounds.width)
                let h = round(window.bounds.height)
                // iPhone Air (420×912pt) 灵动岛位置更靠下，原生顶部安全区为 68pt，高于常规机型的 54/59/62pt。
                if w == 420 && h == 912 { return 68 }
                if (w == 402 && h == 874) || (w == 440 && h == 956) { return 62 }
                if (w == 393 && h == 852) || (w == 430 && h == 932) { return 59 }
                return 0
            }()
            let minPortraitBottom: CGFloat = (isPortrait && minPortraitTop > 0) ? 34 : 0
            let expectedTop = max(winInsets.top, statusBarTop, minPortraitTop)
            let expectedBottom = max(winInsets.bottom, minPortraitBottom)
            let frameInWindow = convert(bounds, to: window)
            let topDeficit = max(0, expectedTop - frameInWindow.minY)
            let bottomClearance = max(0, window.bounds.height - frameInWindow.maxY)
            let bottomDeficit = max(0, expectedBottom - bottomClearance)
            let comp = EdgeInsets(top: topDeficit, leading: 0, bottom: bottomDeficit, trailing: 0)
            let measuredWin = EdgeInsets(
                top: expectedTop,
                leading: winInsets.left,
                bottom: expectedBottom,
                trailing: winInsets.right
            )
            guard !hasReported
                || abs(lastCompensation.top - comp.top) > 0.5
                || abs(lastCompensation.bottom - comp.bottom) > 0.5
                || abs(lastWindowInsets.top - measuredWin.top) > 0.5
                || abs(lastWindowInsets.bottom - measuredWin.bottom) > 0.5 else { return }
            hasReported = true
            lastCompensation = comp
            lastWindowInsets = measuredWin
            onUpdate?(comp, measuredWin)
        }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
    }
}



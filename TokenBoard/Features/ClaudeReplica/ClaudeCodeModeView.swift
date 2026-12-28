import SwiftUI
import UIKit

/// </> Code 模式主视图：展示宿主设备状态、工作区/会话分组、搜索筛选与新建入口。
struct ClaudeCodeModeView: View {
    @Bindable var store: ClaudeChatStore
    @Bindable var codeStore: CodeStore
    @Binding var isSearching: Bool
    var onOpenSidebar: () -> Void
    var onOpenSession: (String) -> Void
    var onOpenConnectors: (() -> Void)?
    var showsLANNotice = false
    var onDismissLANNotice: () -> Void = {}

    @AppStorage(ClaudeFeaturePreference.codeDeviceNameKey) private var codeDeviceName = "Mac mini"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var searchQuery = ""
    @Namespace private var searchTransition
    @State private var pendingSearchSession: CodeSessionSummary?
    @State private var pendingSearchThreadID: String?
    @State private var sessionToRename: CodeSessionSummary?
    @State private var sessionToTrash: CodeSessionSummary?
    @State private var renameTitle = ""
    @State private var managementError: String?
    @State private var selectingSessions = false
    @State private var selectedSessions: Set<String> = []
    @State private var batchTask: Task<Void, Never>?
    @State private var batchID: UUID?
    @State private var batchMessage: String?
    @State private var actionToast: String?
    @State private var actionToastTask: Task<Void, Never>?
    private let searchSource = "code-search"
    @State private var createdSessionID: String?
    @State private var expandedShelves: Set<String> = []
    @State private var collapsedProjects: Set<String> = []
    @AppStorage("code.pinnedSectionCollapsed") private var pinnedSectionCollapsed = false
    @State private var pinnedExpanded: Bool = !UserDefaults.standard.bool(forKey: "code.pinnedSectionCollapsed")
    @State private var pinnedContentHeight: CGFloat = 0
    @State private var showsArchived = false
    @State private var showsScheduledTasks = false
    @State private var showsWorkflows = false
    @State private var sessionToCustomSnooze: CodeSessionSummary?
    @State private var projectFilter: String?
    @State private var showsEmptyProjects = false
    @State private var showsProjects = false
    @State private var showsNewSession = false
    @State private var showsT3QRScanner = false
    @State private var showsQRScanner = false
    @State private var showsLinkPairing = false
    @State private var showsPairing = false

    private struct ProjectOption: Identifiable {
        let id: String
        let title: String
        let project: CodeProject?
        let isNoProject: Bool
    }

    // 只缓存当前筛选。命中时也读取版本号，让 SwiftUI 能持续观察索引更新。
    private final class ListCache {
        weak var owner: CodeStore?
        var revision: UInt64 = 0
        var filter: String?
        var options: [ProjectOption] = []
        var counts: [String: Int] = [:]
        var total = 0
        var filtered: [CodeSessionSummary] = []
        var groups: [SessionGroup] = []
        var nextReminder = Date.distantFuture
        var projects: [String: CodeProject] = [:]
    }

    @State private var listCache = ListCache()

    private var listIndex: ListCache {
        let cache = listCache
        let revision = codeStore.indexRevision
        let now = Date()
        let changed = cache.owner !== codeStore || cache.revision != revision
        if changed {
            cache.owner = codeStore
            cache.revision = revision
            cache.options = buildProjectOptions()
            cache.projects = Dictionary(codeStore.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            cache.counts.removeAll(keepingCapacity: true)
            cache.total = 0
            for session in codeStore.sessions where session.archived != true {
                cache.counts[session.projectId ?? CodeProject.noProjectFilterID, default: 0] += 1
                cache.total += 1
            }
        }
        if changed || cache.filter != projectFilter || now >= cache.nextReminder {
            cache.filter = projectFilter
            cache.filtered = codeStore.sessions.filter { matches($0, project: projectFilter) }
            cache.nextReminder = .distantFuture
            cache.groups = buildSessionGroups(from: cache.filtered, now: now, nextReminder: &cache.nextReminder)
        }
        return cache
    }

    private var projectOptions: [ProjectOption] { listIndex.options }

    private func buildProjectOptions() -> [ProjectOption] {
        var options: [ProjectOption] = codeStore.projects.map {
            ProjectOption(id: $0.id, title: $0.displayTitle, project: $0, isNoProject: $0.isNoProject)
        }
        var seen = Set(options.map(\.id))
        for session in codeStore.sessions {
            guard let projectId = session.projectId, !projectId.isEmpty, seen.insert(projectId).inserted else { continue }
            let name = session.projectName
            let noProject = name == "No project" || name == "无项目"
            options.append(ProjectOption(
                id: projectId,
                title: noProject ? "无项目" : name,
                project: nil,
                isNoProject: noProject
            ))
        }
        if !options.contains(where: \.isNoProject),
           codeStore.sessions.contains(where: { $0.projectId == nil && $0.archived != true }) {
            options.append(ProjectOption(
                id: CodeProject.noProjectFilterID,
                title: "无项目",
                project: nil,
                isNoProject: true
            ))
        }
        // 无项目固定在横滑第二个（第一个是全部项目）。
        if let index = options.firstIndex(where: \.isNoProject) {
            let noProject = options.remove(at: index)
            options.insert(noProject, at: 0)
        }
        return options
    }

    private struct SessionGroup: Identifiable {
        let id: String
        let title: String
        let sessions: [CodeSessionSummary]
        var collapsible: Bool = false
        var defaultCollapsed: Bool = false
    }

    private func matches(_ session: CodeSessionSummary, project: String?) -> Bool {
        guard session.archived != true else { return false }
        guard let project else { return true }
        if project == CodeProject.noProjectFilterID { return session.projectId == nil }
        return session.projectId == project
    }

    private var filteredSessions: [CodeSessionSummary] {
        listIndex.filtered
    }

    private func effectiveListStatus(_ session: CodeSessionSummary) -> String {
        session.listStatus ?? (session.awaitingApproval ? "approval" : session.running ? "working" : "ready")
    }

    private func isActiveAttention(_ session: CodeSessionSummary) -> Bool {
        ["working", "preparing", "approval", "input", "request"].contains(effectiveListStatus(session))
    }

    private func buildSessionGroups(from sessions: [CodeSessionSummary], now: Date, nextReminder: inout Date) -> [SessionGroup] {
        var pinned: [CodeSessionSummary] = []
        var active: [CodeSessionSummary] = []
        var main: [CodeSessionSummary] = []
        var snoozed: [CodeSessionSummary] = []
        var settled: [CodeSessionSummary] = []
        for session in sessions {
            if session.pinnedAt != nil {
                pinned.append(session)
            } else if isActiveAttention(session) {
                active.append(session)
            } else if let until = isoDate(session.snoozedUntil), until > now {
                nextReminder = min(nextReminder, until)
                snoozed.append(session)
            } else if session.settled == true {
                settled.append(session)
            } else {
                main.append(session)
            }
        }
        func byUpdated(_ items: [CodeSessionSummary]) -> [CodeSessionSummary] {
            items.sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.id < $1.id
            }
        }
        func bySnooze(_ items: [CodeSessionSummary]) -> [CodeSessionSummary] {
            items.sorted {
                let l = $0.snoozedUntil ?? ""
                let r = $1.snoozedUntil ?? ""
                if l != r { return l < r }
                return $0.id < $1.id
            }
        }
        // 与 T3 一致：置顶常驻，紧接着高亮置顶「进行中」，稍后提醒与已搞定默认收起。
        var groups: [SessionGroup] = []
        if !pinned.isEmpty {
            let ordered = pinned.sorted { lhs, rhs in
                switch (lhs.pinOrderKey, rhs.pinOrderKey) {
                case let (l?, r?) where l != r: return l < r
                case (_?, nil): return true
                case (nil, _?): return false
                default:
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id < rhs.id
                }
            }
            groups.append(SessionGroup(id: "pinned", title: "置顶", sessions: ordered, collapsible: true, defaultCollapsed: false))
        }
        if !active.isEmpty {
            groups.append(SessionGroup(id: "active", title: "进行中", sessions: byUpdated(active)))
        }
        if !main.isEmpty {
            groups.append(SessionGroup(id: "main", title: "", sessions: byUpdated(main)))
        }
        if !snoozed.isEmpty {
            groups.append(SessionGroup(id: "snoozed", title: "稍后提醒", sessions: bySnooze(snoozed), collapsible: true, defaultCollapsed: true))
        }
        if !settled.isEmpty {
            groups.append(SessionGroup(id: "settled", title: "已搞定", sessions: byUpdated(settled), collapsible: true, defaultCollapsed: true))
        }
        return groups
    }

    private var searchSheet: some View {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let local = query.isEmpty ? Array(filteredSessions.prefix(6)) : filteredSessions.filter { session in
            [session.title, session.projectName, session.cwd, session.gitBranch ?? "", session.preview]
                .contains { $0.localizedCaseInsensitiveContains(query) }
        }
        let localIDs = Set(local.map(\.id))
        let remote = codeStore.searchMatches.filter { !localIDs.contains($0.threadId) }
        return ClaudeZoomSearchContent(query: $searchQuery, placeholder: "搜索会话、工作区或分支") {
            LazyVStack(alignment: .leading, spacing: 0) {
                ClaudeZoomSearchSection(title: query.isEmpty ? "最近会话" : "搜索结果")
                if local.isEmpty && remote.isEmpty && !codeStore.isSearchingThreads {
                    Text("未找到匹配的会话")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 24)
                }
                ForEach(local) { session in
                    Button {
                        ClaudeHaptics.impact()
                        pendingSearchSession = session
                        isSearching = false
                    } label: {
                        sessionRowLabel(session)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 12)
                }
                if !remote.isEmpty {
                    ClaudeZoomSearchSection(title: "对话内容")
                    ForEach(remote) { match in
                        Button {
                            ClaudeHaptics.impact()
                            pendingSearchThreadID = match.threadId
                            isSearching = false
                        } label: {
                            remoteMatchLabel(match)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 12)
                    }
                }
                if codeStore.isSearchingThreads {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.mini)
                        Text("正在搜索对话内容…")
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 10)
                }
            }
            .task(id: query) {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled else { return }
                await codeStore.searchSessions(query)
            }
        }
    }

    private func remoteMatchLabel(_ match: T3ThreadSearchMatch) -> some View {
        let session = codeStore.sessions.first { $0.id == match.threadId }
        return HStack(spacing: 12) {
            (match.source == "user" ? ClaudeGlyph.user : ClaudeGlyph.sparkles).sized(ClaudeGlyph.Size.inline)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text(session.map(sessionTitle) ?? "更早的会话")
                    .font(BoardFont.sans(15, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Text(match.snippet)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 55)
        .contentShape(Rectangle())
    }

    private var deviceDisplayName: String {
        if let name = codeStore.hostStatus?.deviceName, !name.isEmpty {
            return name
        }
        return codeDeviceName.isEmpty ? "Mac mini" : codeDeviceName
    }

    private var canRetryConnection: Bool {
        codeStore.isConfigured && !codeStore.linkPhase.isConnected && !codeStore.isRefreshing
    }

    var body: some View {
        Group {
            if codeStore.isConfigured {
                configuredBody
            } else {
                unconfiguredEmptyBody
            }
        }
        .fullScreenCover(isPresented: $showsT3QRScanner) {
            GenericQRScannerSheet(
                title: "对准 T3 的配对二维码",
                subtitle: "扫码后自动连接"
            ) { scanned in
                handleT3QRScanned(scanned)
            }
        }
        .fullScreenCover(isPresented: $showsQRScanner) {
            CodeQRScannerSheet(
                onPaired: { _ in handleGatewayPaired() },
                onSwitchToLink: { showsLinkPairing = true }
            )
        }
        .sheet(isPresented: $showsLinkPairing) {
            CodeLinkPairingSheet { _ in handleGatewayPaired() }
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(isPresented: $showsPairing) {
            T3PairingSheet { codeStore.notifyConfigurationChanged() }
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .alert("操作未完成", isPresented: Binding(
            get: { managementError != nil }, set: { if !$0 { managementError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(managementError ?? "")
        }
        .onChange(of: projectOptions.map(\.id)) { _, ids in
            // 项目被删除后不要把筛选停在一个已经不存在的项目上
            if let projectFilter, !ids.contains(projectFilter) { self.projectFilter = nil }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var configuredBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Code")
                    .font(BoardFont.sans(28, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .padding(.bottom, 16)
                    .accessibilityAddTraits(.isHeader)

                if showsLANNotice, let onOpenConnectors {
                    ConnectionNoticeBanner(
                        message: ConnectionNoticeBanner.lanMessage,
                        action: onOpenConnectors, onDismiss: onDismissLANNotice
                    )
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                }
                deviceSection
                projectPicker.disabled(batchID != nil)
                sessionsSection
            }
            .padding(.bottom, 28)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .refreshable {
            await codeStore.refreshAll()
        }
        .task {
            await codeStore.refreshAllIfAuto()
            codeStore.refreshWorkingTreeStats(for: codeStore.sessions)
            codeStore.startWorkflowCountsObservation()
            #if DEBUG
            if CommandLine.arguments.contains("--debug-scheduled") { showsScheduledTasks = true }
            if CommandLine.arguments.contains("--debug-archived") { showsArchived = true }
            #endif
        }
        .onChange(of: codeStore.sessions.count) { _, _ in
            codeStore.refreshWorkingTreeStats(for: codeStore.sessions)
        }
        .onChange(of: codeStore.linkPhase) { _, phase in
            if phase.isConnected {
                codeStore.refreshWorkingTreeStats(for: codeStore.sessions)
                codeStore.startWorkflowCountsObservation()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            header
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let actionToast {
                    actionToastView(actionToast)
                }
                if selectingSessions {
                    sessionSelectionBar
                } else {
                    HStack {
                        Spacer()
                        ClaudeNewButton(title: "新建会话") {
                            ClaudeHaptics.impact()
                            showsNewSession = true
                        }
                    }
                    .padding(.horizontal, 23)
                    .padding(.vertical, 8)
                }
            }
        }
        .onChange(of: projectFilter) { _, _ in selectedSessions.removeAll() }
        .onChange(of: codeStore.configurationVersion) { _, _ in exitSessionSelection() }
        .onDisappear { exitSessionSelection() }
        .alert("批量整理", isPresented: Binding(
            get: { batchMessage != nil }, set: { if !$0 { batchMessage = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(batchMessage ?? "")
        }
        .claudeZoomSearch(isPresented: $isSearching, id: searchSource, namespace: searchTransition, onDismiss: finishSearch) {
            searchSheet
        }
        .alert("重命名会话", isPresented: Binding(
            get: { sessionToRename != nil }, set: { if !$0 { sessionToRename = nil } }
        ), presenting: sessionToRename) { session in
            TextField("会话名称", text: $renameTitle)
            Button("取消", role: .cancel) {}
            Button("保存") {
                let title = renameTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { return }
                performSessionAction { try await codeStore.renameSession(id: session.id, title: title) }
            }
        }
        .alert("删除会话？", isPresented: Binding(
            get: { sessionToTrash != nil }, set: { if !$0 { sessionToTrash = nil } }
        ), presenting: sessionToTrash) { session in
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                performSessionAction { try await codeStore.manageSession(id: session.id, action: "trash") }
            }
        } message: { session in
            Text("「\(sessionTitle(session))」将从 T3 中删除，删除后无法恢复。")
        }
        .sheet(isPresented: $showsArchived) {
            CodeArchivedSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(isPresented: $showsScheduledTasks) {
            CodeScheduledTasksSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(isPresented: $showsWorkflows) {
            CodeWorkflowsSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(item: $sessionToCustomSnooze) { target in
            CodeSnoozeCustomSheet { targetDate in
                snooze(target, until: targetDate)
            }
        }
        .sheet(isPresented: $showsProjects) {
            CodeProjectsSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.groupedBackground)
        }
        .sheet(isPresented: $showsNewSession, onDismiss: {
            guard let id = createdSessionID else { return }
            createdSessionID = nil
            onOpenSession(id)
        }) {
            CodeNewSessionSheet(
                store: codeStore,
                initialEngine: nil,
                initialProjectID: projectFilter
            ) { createdSessionID = $0 }
            .presentationDetents([.large])
            .presentationCornerRadius(ClaudeRadius.sheet)
            .presentationDragIndicator(.hidden)
            .presentationBackground(ClaudePalette.groupedBackground)
        }
    }

    private func openConnectors() {
        if let onOpenConnectors { onOpenConnectors() }
        else { store.isSettingsPresented = true }
    }

    private var unconfiguredEmptyBody: some View {
        GeometryReader { geo in
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    Spacer(minLength: 24)

                    VStack(spacing: 14) {
                        ZStack {
                            Circle()
                                .fill(ClaudePalette.composerPlusFill)
                                .frame(width: 64, height: 64)
                            ClaudeGlyph.code.sized(25)
                                .foregroundStyle(BoardTheme.accent)
                        }
                        .accessibilityHidden(true)

                        Text("连接 Mac 上的 T3")
                            .font(BoardFont.sans(23, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)

                        Text("在 Mac 打开 T3 生成配对二维码，\n扫码或输入一次性配对码即可直接同步会话与用量。")
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3.5)
                            .padding(.horizontal, 12)
                    }

                    if MacT3GatewayClient.isConfigured, case .online(let gateway) = codeStore.macGatewayState {
                        macGatewayQuickActionCard(gateway)
                            .frame(maxWidth: 320)
                            .padding(.top, 20)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        onboardingStep(
                            number: 1,
                            title: "在 Mac 的 T3 里打开配对",
                            detail: "生成一次性配对二维码或配对码"
                        )
                        onboardingStep(
                            number: 2,
                            title: "用 TokenBoard 扫码连接",
                            detail: "局域网或隧道直连 T3，无需额外安装网关"
                        )
                    }
                    .padding(18)
                    .frame(maxWidth: 320)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .strokeBorder(ClaudePalette.border, lineWidth: 0.6)
                    )
                    .padding(.top, 24)

                    CodePairingActions(
                        scanTitle: "扫码配对 T3", linkTitle: "输入配对码",
                        onScan: { showsT3QRScanner = true }, onPaste: { showsPairing = true }
                    )
                    .frame(maxWidth: 280)
                    .padding(.top, 24)

                    Button {
                        ClaudeHaptics.impact()
                        showsQRScanner = true
                    } label: {
                        Text("使用 tbcode 一次性配对（含 Chat 与扩展用量）")
                            .font(BoardFont.sans(13.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 12)

                    Button {
                        ClaudeHaptics.impact()
                        openConnectors()
                    } label: {
                        Text("手动配置局域网 / Tailscale / 隧道")
                            .font(BoardFont.sans(13.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 36)
                }
                .frame(maxWidth: .infinity, minHeight: geo.size.height)
                .padding(.horizontal, 24)
            }
        }
        .task {
            if MacT3GatewayClient.isConfigured {
                await codeStore.probeMacGatewayStatus(force: true)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: "Code", leading: .menu(onOpenSidebar)) {
                ClaudeCircleIconButton(accessibilityLabel: "打开设置与连接") {
                    ClaudeHaptics.impact()
                    openConnectors()
                } label: {
                    ClaudeGlyph.sliders.sized(17)
                        .foregroundStyle(ClaudePalette.iconInk)
                }
            }
        }
    }

    @ViewBuilder
    private func deviceActionControl(for state: CodeConnectionState) -> some View {
        switch state {
        case .macConnectedT3Stopped(let canLaunch, _) where canLaunch:
            Button {
                ClaudeHaptics.impact()
                Task { await codeStore.launchRemoteT3AndConnect() }
            } label: {
                Text("启动 T3")
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.canvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(ClaudePalette.ink, in: Capsule())
            }
            .buttonStyle(.plain)

        case .launchingT3:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                    .tint(BoardTheme.accent)
                Text("启动中")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(BoardTheme.accent.opacity(0.10), in: Capsule())

        case .authInvalid(let canAutoRepair, _):
            Button {
                ClaudeHaptics.impact()
                if canAutoRepair {
                    Task { await codeStore.repairT3FromGateway() }
                } else {
                    openConnectors()
                }
            } label: {
                Text(codeStore.isRepairingT3 ? "配对中" : (canAutoRepair ? "重新配对" : "去配对"))
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.canvas)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5.5)
                    .background(ClaudePalette.ink, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(codeStore.isRepairingT3)

        case .noNetwork:
            EmptyView()

        case .connected:
            if let pending = codeStore.hostStatus?.pendingApprovals, pending > 0 {
                statusPill("\(pending) 待审批", tint: ClaudePalette.claudeCoral)
            } else if let running = codeStore.hostStatus?.runningSessions, running > 0 {
                statusPill("\(running) 运行中", tint: ClaudePalette.statusGreen)
            }

        case .macOffline, .t3NotInstalled, .macConnectedT3Stopped, .connecting, .reconnecting, .unconfigured:
            if codeStore.isConfigured {
                Button {
                    ClaudeHaptics.impact()
                    Task { await codeStore.forceReconnectNow() }
                } label: {
                    Text("重试")
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(ClaudePalette.surface, in: Capsule())
                        .overlay {
                            Capsule()
                                .strokeBorder(ClaudePalette.border.opacity(0.55), lineWidth: 0.5)
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func deviceInlineHint(for state: CodeConnectionState) -> String? {
        if let err = codeStore.t3LaunchError, !err.isEmpty {
            return err
        }
        if case .macConnectedT3Stopped(_, let quarantined) = state, quarantined {
            return "检测到 T3 带有 macOS 首次打开隔离标记，若远程启动无响应请先在 Mac 上打开一次 T3。"
        }
        return nil
    }

    @ViewBuilder
    private func macGatewayQuickActionCard(_ gateway: MacT3GatewayStatus) -> some View {
        let canLaunch = !gateway.running && gateway.canLaunch
        if gateway.running || canLaunch {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(gateway.running ? ClaudePalette.statusGreen : BoardTheme.accent)
                        .frame(width: 8, height: 8)
                    Text(gateway.running ? "Mac 上的 T3 已就绪" : "Mac 已连接，T3 未启动")
                        .font(BoardFont.sans(15, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                }
                Text(gateway.running ? "已检测到本机 T3 运行中，可直接通过 tbcode 自动完成配对。" : "Mac 端 tbcode 在线，点击下方按钮可远程启动 T3 并自动配对。")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(2.5)
                if let err = codeStore.t3LaunchError, !err.isEmpty {
                    Text(err)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.destructive)
                }
                Button {
                    ClaudeHaptics.impact()
                    Task {
                        if gateway.running {
                            await codeStore.repairT3FromGateway()
                        } else {
                            await codeStore.launchRemoteT3AndConnect()
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if codeStore.isLaunchingT3 || codeStore.isRepairingT3 {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(ClaudePalette.canvas)
                        }
                        Text(codeStore.isLaunchingT3 ? "正在启动 T3…" : (gateway.running ? "一键自动配对" : "启动 T3 并配对"))
                            .font(BoardFont.sans(14, weight: .semibold))
                    }
                    .foregroundStyle(ClaudePalette.canvas)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(ClaudePalette.ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(codeStore.isLaunchingT3 || codeStore.isRepairingT3)
            }
            .padding(16)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(ClaudePalette.border, lineWidth: 0.6)
            )
        }
    }

    private func onboardingStep(number: Int, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(BoardFont.sans(12.5, weight: .semibold))
                .foregroundStyle(BoardTheme.accent)
                .frame(width: 24, height: 24)
                .background(BoardTheme.accent.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(BoardFont.sans(14.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text(detail)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(2)
            }
            Spacer(minLength: 0)
        }
    }

    private func handleT3QRScanned(_ raw: String) {
        guard let parsed = T3PairingLink.parse(raw) else {
            managementError = "无法识别这个二维码，请对准 T3 的配对二维码。"
            return
        }
        let address = parsed.address ?? T3Settings.baseURLText
        guard !address.isEmpty else {
            showsPairing = true
            return
        }
        Task {
            do {
                try await T3Settings.pair(baseURL: address, code: parsed.code)
                ClaudeHaptics.impact()
                codeStore.notifyConfigurationChanged()
            } catch {
                managementError = error.localizedDescription
            }
        }
    }

    private func handleGatewayPaired() {
        ClaudeHaptics.impact()
        codeStore.notifyConfigurationChanged()
    }

    private var header: some View {
        ClaudeFloatingHeaderBar(leading: .menu(onOpenSidebar), showsBlurBackdrop: true) {
            ClaudeJoinedCapsule {
                Button {
                    ClaudeHaptics.impact()
                    exitSessionSelection()
                    isSearching = true
                } label: {
                    ClaudeGlyph.search.sized(17)
                        .foregroundStyle(ClaudePalette.iconInk)
                        .offset(x: 1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .claudeZoomSearchSource(
                    id: searchSource, namespace: searchTransition, color: ClaudePalette.canvas, showsRestingFill: false
                )
                .accessibilityLabel("搜索编程会话")
                .disabled(batchID != nil)
            } trailing: {
                Menu {
                    headerMenuItems
                } label: {
                    ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                        .foregroundStyle(ClaudePalette.moreInk)
                        .offset(x: 2.0 / 3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .tint(ClaudePalette.ink)
                .accessibilityLabel("会话管理")
            }
        }
    }

    @ViewBuilder
    private var headerMenuItems: some View {
        Button {
            ClaudeHaptics.selection()
            selectedSessions.removeAll()
            selectingSessions = true
        } label: {
            Label("选择会话", systemImage: "checkmark.circle")
        }
        .disabled(selectingSessions || filteredSessions.isEmpty || !codeStore.linkPhase.isConnected)
        Button {
            ClaudeHaptics.impact()
            showsArchived = true
        } label: {
            Label("已归档 \(codeStore.archivedSessions.count)", image: "ClaudeIconArchive")
        }
        Button {
            ClaudeHaptics.impact()
            showsScheduledTasks = true
        } label: {
            Label("定时任务", image: "ClaudeIconHistory")
        }
        Button {
            ClaudeHaptics.impact()
            showsWorkflows = true
        } label: {
            let badge = codeStore.workflowCounts.badgeCount
            Label(
                badge > 0 ? "工作流（\(badge)）" : "工作流",
                systemImage: "point.3.connected.trianglepath.dotted"
            )
        }
        Button {
            ClaudeHaptics.impact()
            showsProjects = true
        } label: {
            Label("管理项目", image: "ClaudeIconFolder")
        }
    }

    @ViewBuilder
    private var deviceSection: some View {
        Text("设备")
            .font(BoardFont.sans(13.5))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.horizontal, 24)
            .padding(.bottom, 10)

        let state = codeStore.connectionState
        let row = HStack(spacing: 12) {
            ZStack(alignment: .topTrailing) {
                ClaudeGlyph.laptop.sized(ClaudeGlyph.Size.emphasis)
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .frame(width: 24, height: 24)
                CodeLinkDot(phase: codeStore.linkPhase, connectionState: state)
                    .offset(x: 2, y: 1)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(deviceDisplayName)
                    .font(BoardFont.sans(16))
                    .foregroundStyle(ClaudePalette.ink)
                CodeLinkStatusText(
                    phase: codeStore.linkPhase,
                    hostStatus: codeStore.hostStatus,
                    isConfigured: codeStore.isConfigured,
                    hasCachedSessions: !codeStore.sessions.isEmpty,
                    connectionState: state
                )
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                deviceActionControl(for: state)
            }
        }
        .padding(.horizontal, 24)
        .frame(minHeight: 54)
        .contentShape(Rectangle())

        if canRetryConnection {
            Button {
                ClaudeHaptics.impact()
                openConnectors()
            } label: {
                row
            }
            .buttonStyle(.plain)
        } else {
            row
        }

        if let hint = deviceInlineHint(for: state) {
            Text(hint)
                .font(BoardFont.sans(12))
                .foregroundStyle(codeStore.t3LaunchError != nil ? ClaudePalette.destructive : ClaudePalette.secondaryInk)
                .padding(.horizontal, 24)
                .padding(.bottom, 8)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var projectPicker: some View {
        let allOptions = projectOptions
        let counts = listIndex.counts
        let primaryOptions = allOptions.filter { option in
            option.isNoProject || (counts[option.id] ?? 0) > 0 || projectFilter == option.id
        }
        let emptyOptions = allOptions.filter { option in
            !option.isNoProject && (counts[option.id] ?? 0) == 0 && projectFilter != option.id
        }

        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                projectChip(id: nil, label: "全部项目", count: listIndex.total, option: nil)
                ForEach(primaryOptions) { option in
                    projectChip(
                        id: option.id,
                        label: option.title,
                        count: counts[option.id] ?? 0,
                        option: option
                    )
                }
                if showsEmptyProjects {
                    ForEach(emptyOptions) { option in
                        projectChip(
                            id: option.id,
                            label: option.title,
                            count: 0,
                            option: option
                        )
                    }
                }
                if !emptyOptions.isEmpty {
                    emptyProjectsToggleChip(expanded: showsEmptyProjects, hiddenCount: emptyOptions.count)
                }
            }
            .padding(.horizontal, 24)
            .contextMenu {
                Button {
                    ClaudeHaptics.impact()
                    showsProjects = true
                } label: {
                    Label("管理项目", image: "ClaudeIconFolder")
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func emptyProjectsToggleChip(expanded: Bool, hiddenCount: Int) -> some View {
        Button {
            ClaudeHaptics.impact()
            withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                showsEmptyProjects.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                (expanded ? ClaudeGlyph.back : ClaudeGlyph.more).sized(ClaudeGlyph.Size.inline)
                    .accessibilityHidden(true)
                Text(expanded ? "收起" : "更多")
                    .font(BoardFont.sans(13, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                if !expanded {
                    Text("\(hiddenCount)")
                        .font(BoardFont.sans(11.5))
                        .foregroundStyle(ClaudePalette.placeholderInk)
                }
            }
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(ClaudePalette.canvas, in: Capsule())
            .overlay {
                Capsule().strokeBorder(ClaudePalette.border.opacity(0.55), lineWidth: 0.75)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("code.project.toggleEmpty")
        .accessibilityLabel(expanded ? "收起空项目" : "展开 \(hiddenCount) 个无会话项目")
    }

    private func projectChip(id: String?, label: String, count: Int, option: ProjectOption?) -> some View {
        let selected = projectFilter == id
        return Button {
            guard !selected else { return }
            ClaudeHaptics.impact()
            withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                projectFilter = id
            }
        } label: {
            HStack(spacing: 6) {
                if let option {
                    CodeProjectIconView(
                        project: option.project,
                        fallbackName: option.title,
                        size: 14
                    )
                } else {
                    ClaudeGlyph.grid.sized(ClaudeGlyph.Size.inline)
                        .accessibilityHidden(true)
                }
                Text(label)
                    .font(BoardFont.sans(13, weight: selected ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize()
                if count > 0 {
                    Text("\(count)")
                        .font(BoardFont.sans(11.5))
                        .foregroundStyle(ClaudePalette.placeholderInk)
                }
            }
            .foregroundStyle(selected ? ClaudePalette.ink : ClaudePalette.secondaryInk)
            .padding(.horizontal, 11)
            .frame(minHeight: 34)
            .background(selected ? ClaudePalette.composerPlusFill : ClaudePalette.canvas, in: Capsule())
            .overlay {
                Capsule().strokeBorder(ClaudePalette.border.opacity(selected ? 0.9 : 0.55), lineWidth: 0.75)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("code.project.\(id ?? "all")")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var sessionsSection: some View {
        let sessions = filteredSessions
        let projectsByID = listIndex.projects
        if !codeStore.isConfigured {
            unconfiguredCard
                .padding(.horizontal, 20)
                .padding(.top, 18)
        } else if sessions.isEmpty {
            emptyStateCard
                .padding(.horizontal, 20)
                .padding(.top, 18)
        } else {
            let groups = listIndex.groups
            Spacer().frame(height: 14)
            ForEach(groups) { group in
                if group.id == "pinned" {
                    pinnedSectionCard(group, projectsByID: projectsByID)
                } else if group.id == "main" {
                    sessionList(group.sessions, projectsByID: projectsByID)
                } else {
                    groupHeader(group)
                    if isExpanded(group) {
                        sessionList(group.sessions, projectsByID: projectsByID)
                    }
                }
            }
        }
    }

    private struct NoHighlightButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
        }
    }

    @ViewBuilder
    private func pinnedSectionCard(_ group: SessionGroup, projectsByID: [String: CodeProject]) -> some View {
        let expanded = pinnedExpanded
        let canToggle = group.collapsible && batchID == nil
        VStack(spacing: 0) {
            Button {
                guard canToggle else { return }
                let nextExpanded = !pinnedExpanded
                ClaudeHaptics.impact()
                if !nextExpanded && selectingSessions {
                    selectedSessions.subtract(group.sessions.map(\.id))
                }
                withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                    pinnedExpanded = nextExpanded
                }
                UserDefaults.standard.set(!nextExpanded, forKey: "code.pinnedSectionCollapsed")
            } label: {
                HStack(spacing: 8) {
                    ClaudeGlyph.pinOutline.sized(ClaudeGlyph.Size.inline)
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(group.title)
                        .font(BoardFont.sans(13, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink.opacity(0.9))
                    Spacer()
                    HStack(spacing: 6) {
                        Text("\(group.sessions.count)")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                }
                .lineLimit(1)
                .padding(.horizontal, 16)
                .frame(minHeight: 42)
                .contentShape(Rectangle())
            }
            .buttonStyle(NoHighlightButtonStyle())
            .accessibilityAddTraits(.isHeader)
            .accessibilityValue(expanded ? "已展开" : "已折叠")

            ZStack(alignment: .top) {
                VStack(spacing: 0) {
                    ClaudeDivider(leading: 14, trailing: 14)
                    VStack(spacing: 0) {
                        ForEach(Array(group.sessions.enumerated()), id: \.element.id) { index, session in
                            sessionRow(session, projectsByID: projectsByID, surfaceColor: ClaudePalette.softCard)
                            if index + 1 < group.sessions.count {
                                ClaudeDivider(leading: 42, trailing: 12)
                            }
                        }
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    if newHeight > 0 {
                        pinnedContentHeight = newHeight
                    }
                }
                .opacity(expanded ? 1 : 0)
                .allowsHitTesting(expanded)
                .accessibilityHidden(!expanded)
            }
            .frame(
                height: expanded ? (pinnedContentHeight > 0 ? pinnedContentHeight : nil) : 0,
                alignment: .top
            )
            .clipped()
        }
        .background(ClaudePalette.softCard, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 20)
        .padding(.top, 2)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private func groupHeader(_ group: SessionGroup) -> some View {
        let expanded = isExpanded(group)
        Button {
            guard group.collapsible, batchID == nil else { return }
            ClaudeHaptics.impact()
            withAnimation(ClaudeMotion.snappy) {
                if expanded {
                    if selectingSessions { selectedSessions.subtract(group.sessions.map(\.id)) }
                    if group.id == "pinned" {
                        pinnedSectionCollapsed = true
                    } else if group.defaultCollapsed {
                        expandedShelves.remove(group.id)
                    } else {
                        collapsedProjects.insert(group.id)
                    }
                } else if group.id == "pinned" {
                    pinnedSectionCollapsed = false
                } else if group.defaultCollapsed {
                    expandedShelves.insert(group.id)
                } else {
                    collapsedProjects.remove(group.id)
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let dot = groupDotColor(group) {
                    Circle().fill(dot).frame(width: 6, height: 6)
                }
                Text(group.title)
                Text("\(group.sessions.count)")
                    .foregroundStyle(ClaudePalette.placeholderInk)
                Spacer()
                if group.collapsible {
                    (expanded ? ClaudeGlyph.down : ClaudeGlyph.chevron).sized(ClaudeGlyph.Size.inline)
                        .frame(width: 44, height: 32, alignment: .trailing)
                        .contentShape(Rectangle())
                }
            }
            .font(BoardFont.sans(12.5, weight: .medium))
            .foregroundStyle(ClaudePalette.placeholderInk)
            .lineLimit(1)
            .padding(.leading, 24)
            .padding(.trailing, 20)
            .padding(.top, group.collapsible ? 8 : 14)
            .padding(.bottom, group.collapsible ? 2 : 6)
            .frame(minHeight: group.collapsible ? 40 : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sessionList(_ sessions: [CodeSessionSummary], projectsByID: [String: CodeProject]) -> some View {
        let eagerCount = 20
        let eagerSessions = Array(sessions.prefix(eagerCount))
        let lazySessions = Array(sessions.dropFirst(eagerCount))
        return VStack(spacing: 1) {
            ForEach(eagerSessions) { session in
                sessionRow(session, projectsByID: projectsByID, surfaceColor: ClaudePalette.canvas)
            }
            if !lazySessions.isEmpty {
                LazyVStack(spacing: 1) {
                    ForEach(lazySessions) { session in
                        sessionRow(session, projectsByID: projectsByID, surfaceColor: ClaudePalette.canvas)
                    }
                }
            }
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder
    private func sessionRow(
        _ session: CodeSessionSummary,
        projectsByID: [String: CodeProject],
        surfaceColor: Color = ClaudePalette.canvas
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        if selectingSessions {
            let selected = selectedSessions.contains(session.id)
            Button {
                ClaudeHaptics.selection()
                if selected { selectedSessions.remove(session.id) }
                else if selectedSessions.count < CodeBulkTriage.selectionLimit { selectedSessions.insert(session.id) }
                else { batchMessage = "每次最多整理 \(CodeBulkTriage.selectionLimit) 个会话。" }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(selected ? BoardTheme.accent : ClaudePalette.secondaryInk)
                        .frame(width: 29)
                        .accessibilityHidden(true)
                    sessionRowLabel(session, projectsByID: projectsByID, surfaceColor: surfaceColor)
                }
                .padding(.leading, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clipShape(shape)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .disabled(batchID != nil)
        } else {
            Button {
                ClaudeHaptics.impact()
                onOpenSession(session.id)
            } label: {
                sessionRowLabel(session, projectsByID: projectsByID, surfaceColor: surfaceColor)
            }
            .buttonStyle(.plain)
            .clipShape(shape)
            .contentShape(.contextMenuPreview, shape)
            .contextMenu {
                sessionSwiftUIMenu(session)
            } preview: {
                CodeConversationPreview(store: codeStore, session: session)
                    .environment(\.colorScheme, colorScheme)
            }
        }
    }

    private var selectedVisibleIDs: [String] {
        var seen = Set<String>()
        return listIndex.groups.filter { isExpanded($0) }.flatMap(\.sessions)
            .map(\.id).filter { selectedSessions.contains($0) && seen.insert($0).inserted }
    }

    private var sessionSelectionBar: some View {
        HStack(spacing: 14) {
            Button(batchID == nil ? "退出多选" : "停止剩余") {
                if let batchTask { batchTask.cancel() }
                else { exitSessionSelection() }
            }
            .font(BoardFont.sans(13, weight: .medium))
            .foregroundStyle(ClaudePalette.secondaryInk)
            Spacer()
            if batchID != nil { ProgressView().controlSize(.small) }
            Text("已选 \(selectedVisibleIDs.count) 个")
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
            Menu {
                Button("搞定") { runBulkTriage(.settle) }
                Button("取消搞定") { runBulkTriage(.unsettle) }
                Button("稍后提醒 · 1 小时") { runBulkTriage(.snooze(Date().addingTimeInterval(3600))) }
                Button("取消提醒") { runBulkTriage(.unsnooze) }
                Button("标为未读") { runBulkTriage(.markUnread) }
            } label: {
                Text("整理")
                    .font(BoardFont.sans(13, weight: .semibold))
                    .foregroundStyle(BoardTheme.accent)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(BoardTheme.accent.opacity(0.13), in: Capsule())
            }
            .disabled(batchID != nil || selectedVisibleIDs.isEmpty || !codeStore.linkPhase.isConnected)
            .accessibilityLabel("批量整理所选会话")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
        .padding(.vertical, 9)
        .background(ClaudePalette.canvas)
    }

    private func runBulkTriage(_ action: CodeBulkTriage) {
        let ids = selectedVisibleIDs
        guard batchID == nil, !ids.isEmpty else { return }
        let id = UUID()
        batchID = id
        batchTask = Task {
            do {
                let result = try await codeStore.organizeSessions(ids: ids, action: action)
                guard batchID == id else { return }
                var messages = ["T3 已确认 \(result.confirmed) 项。"]
                if result.skipped > 0 { messages.append("\(result.skipped) 项不符合条件或状态已变。") }
                if result.rejected > 0 { messages.append("T3 拒绝 \(result.rejected) 项。") }
                if result.unconfirmed > 0 { messages.append("\(result.unconfirmed) 项状态未确认，请先刷新再试。") }
                if result.unattempted > 0 { messages.append("\(result.unattempted) 项未发送。") }
                exitSessionSelection()
                batchMessage = messages.joined()
            } catch {
                guard batchID == id else { return }
                exitSessionSelection()
                if !(error is CancellationError) { batchMessage = error.localizedDescription }
            }
        }
    }

    private func exitSessionSelection() {
        batchTask?.cancel()
        batchTask = nil
        batchID = nil
        selectedSessions.removeAll()
        selectingSessions = false
    }

    /// 与 T3 的 shouldRecedeThreadListRow 一致：已读或进行中的行退到背景里。
    private func isExpanded(_ group: SessionGroup) -> Bool {
        guard group.collapsible else { return true }
        if group.id == "pinned" { return !pinnedSectionCollapsed }
        return group.defaultCollapsed ? expandedShelves.contains(group.id) : !collapsedProjects.contains(group.id)
    }

    private func rowSubtitleError(_ session: CodeSessionSummary) -> String? {
        let status = session.listStatus ?? "ready"
        guard status == "failed" || status == "limited",
              let error = session.lastError, !error.isEmpty else { return nil }
        return error
    }

    private func projectFor(_ session: CodeSessionSummary, in projectsByID: [String: CodeProject]?) -> CodeProject? {
        guard let projectId = session.projectId else { return nil }
        if let projectsByID { return projectsByID[projectId] }
        return codeStore.projects.first { $0.id == projectId }
    }

    private func projectDisplayName(_ session: CodeSessionSummary, project: CodeProject?) -> String {
        if let project { return project.displayTitle }
        if session.projectName == "No project" { return "无项目" }
        return session.projectName.isEmpty ? "未归属项目" : session.projectName
    }

    /// 分组标题前的状态点，取组内最高优先级状态（红失败/限额、主色运行中、珊瑚待处理、绿未读）。
    private func groupDotColor(_ group: SessionGroup) -> Color? {
        let statuses = group.sessions.map(effectiveListStatus)
        if statuses.contains(where: { $0 == "failed" || $0 == "limited" }) { return ClaudePalette.destructive }
        if statuses.contains(where: { ["approval", "input", "request"].contains($0) }) { return ClaudePalette.claudeCoral }
        if statuses.contains(where: { ["working", "preparing"].contains($0) }) { return BoardTheme.accent }
        if group.sessions.contains(where: { $0.unread == true }) { return ClaudePalette.statusGreen }
        return nil
    }

    private func sessionRowLabel(
        _ session: CodeSessionSummary,
        projectsByID: [String: CodeProject]? = nil,
        surfaceColor: Color = ClaudePalette.canvas
    ) -> some View {
        let project = projectFor(session, in: projectsByID)
        let treeStats = codeStore.workingTreeStats[session.cwd]
        return CodeSessionRowLabel(
            title: sessionTitle(session),
            engine: session.engine,
            engineDriver: session.engineDriver,
            listStatus: effectiveListStatus(session),
            unread: session.unread == true,
            isRegeneratingTitle: codeStore.regeneratingTitleSessionIDs.contains(session.id),
            errorText: rowSubtitleError(session),
            draftPreview: codeStore.draftPreview(for: session.id),
            project: project,
            projectDisplayName: projectDisplayName(session, project: project),
            gitBranch: session.gitBranch,
            addedLines: treeStats?.added ?? session.gitAdded,
            removedLines: treeStats?.removed ?? session.gitRemoved,
            subagentCount: session.totalSubagentCount,
            runningSubagentCount: session.activeSubagentCount,
            isPinned: session.pinnedAt != nil,
            isSnoozed: session.snoozedUntil != nil,
            activityStartedAt: session.activityStartedAt,
            updatedAt: session.updatedAt,
            surfaceColor: surfaceColor,
            colorScheme: colorScheme
        )
        .equatable()
    }

    /// 行尾状态，文案与优先级照 T3 的 resolveThreadListStatus。
    @ViewBuilder
    private func statusTrailing(_ session: CodeSessionSummary) -> some View {
        switch effectiveListStatus(session) {
        case "approval":
            statusPill("待审批", tint: ClaudePalette.claudeCoral)
        case "input":
            statusPill("待回答", tint: ClaudePalette.claudeCoral)
        case "request":
            statusPill("待确认", tint: ClaudePalette.claudeCoral)
        case "preparing":
            HStack(spacing: 5) {
                CodePulsingDot(color: BoardTheme.accent)
                Text("准备中")
                    .font(BoardFont.sans(11.5, weight: .semibold))
            }
            .foregroundStyle(BoardTheme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(BoardTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
            .accessibilityLabel("正在准备")
        case "working":
            HStack(spacing: 5) {
                CodePulsingDot(color: BoardTheme.accent)
                if let date = isoDate(session.activityStartedAt) {
                    Text(date, style: .timer)
                        .font(BoardFont.mono(11.5, weight: .semibold))
                        .monospacedDigit()
                } else {
                    Text("运行中")
                        .font(BoardFont.sans(11.5, weight: .semibold))
                }
            }
            .foregroundStyle(BoardTheme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(BoardTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
            .accessibilityLabel("运行中")
        case "waiting":
            Text("等待中").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
        case "failed":
            ClaudeGlyph.alertCircle.sized(13)
                .font(.system(size: 13))
                .foregroundStyle(ClaudePalette.destructive)
                .accessibilityLabel("失败")
        case "limited":
            Text("限额").font(BoardFont.sans(12, weight: .medium)).foregroundStyle(ClaudePalette.claudeCoral)
        default:
            if session.unread == true {
                ClaudeGlyph.seal.sized(13)
                    .font(.system(size: 13))
                    .foregroundStyle(ClaudePalette.statusGreen)
                    .accessibilityLabel("已完成，未读")
            } else {
                Text(relativeTimeString(from: session.updatedAt))
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.placeholderInk)
            }
        }
    }

    private func isoDate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return ClaudeDateParser.parse(raw)
    }

    @ViewBuilder
    private func sessionSwiftUIMenu(_ session: CodeSessionSummary) -> some View {
        let busy = session.running || session.awaitingApproval
        let archived = session.archived == true
        let pinned = session.pinnedAt != nil
        let snoozed = session.snoozedUntil != nil
        let settled = session.settled == true

        Button {
            performSessionAction {
                try await codeStore.organizeSession(id: session.id, action: settled ? "unsettle" : "settle")
            }
        } label: {
            Label(settled ? "取消搞定" : "搞定", systemImage: settled ? "arrow.uturn.backward" : "checkmark")
        }

        Menu {
            let now = Date()
            let oneHour = CodeSnoozePreset.oneHour(from: now)
            let threeHours = CodeSnoozePreset.threeHours(from: now)
            let tonight = CodeSnoozePreset.tonight(from: now)
            let tomorrow = CodeSnoozePreset.tomorrowMorning(from: now)
            let nextWeek = CodeSnoozePreset.nextMondayMorning(from: now)

            Button {
                snooze(session, until: oneHour)
            } label: {
                Text("1 小时后")
                Text(CodeSnoozePreset.timeLabel(oneHour))
            }
            Button {
                snooze(session, until: threeHours)
            } label: {
                Text("3 小时后")
                Text(CodeSnoozePreset.timeLabel(threeHours))
            }
            if let tonight {
                Button {
                    snooze(session, until: tonight)
                } label: {
                    Text("今天晚上")
                    Text(CodeSnoozePreset.timeLabel(tonight))
                }
            }
            Button {
                snooze(session, until: tomorrow)
            } label: {
                Text("明天")
                Text(CodeSnoozePreset.timeLabel(tomorrow))
            }
            Button {
                snooze(session, until: nextWeek)
            } label: {
                Text("下周")
                Text(CodeSnoozePreset.weekdayTimeLabel(nextWeek))
            }
            Button {
                performSessionAction {
                    try await codeStore.organizeSession(
                        id: session.id,
                        action: "snooze",
                        snoozedUntilISO: CodeSnoozePreset.indefiniteISO
                    )
                }
            } label: {
                Text("无限期")
            }
            Button {
                sessionToCustomSnooze = session
            } label: {
                Text("自定义...")
            }
            if snoozed {
                Divider()
                Button {
                    performSessionAction {
                        try await codeStore.organizeSession(id: session.id, action: "unsnooze")
                    }
                } label: {
                    Label("取消稍后处理", systemImage: "bell.slash")
                }
            }
        } label: {
            Label("稍后处理", systemImage: "clock")
        }

        Button {
            performSessionAction {
                try await codeStore.organizeSession(id: session.id, action: pinned ? "unpin" : "pin")
            }
        } label: {
            Label(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin")
        }

        Button {
            ClaudeHaptics.selection()
            selectingSessions = true
            selectedSessions = [session.id]
        } label: {
            Label("选择", systemImage: "checkmark.circle")
        }

        Button {
            renameTitle = sessionTitle(session)
            sessionToRename = session
        } label: {
            Label("重命名", systemImage: "square.and.pencil")
        }

        Menu {
            Button {
                performSessionAction {
                    try await codeStore.organizeSession(id: session.id, action: "mark_unread")
                }
            } label: {
                Label("标为未读", systemImage: "envelope.badge")
            }
            let isRegenerating = codeStore.regeneratingTitleSessionIDs.contains(session.id)
            Button {
                showActionToast("正在生成标题…", duration: 2.0)
                performSessionAction(successToast: "标题已更新") {
                    try await codeStore.regenerateSessionTitle(id: session.id)
                }
            } label: {
                Label(isRegenerating ? "正在生成标题…" : "重新生成标题", systemImage: "arrow.clockwise")
            }
            .disabled(isRegenerating)
            Button {
                UIPasteboard.general.string = sessionTitle(session)
                ClaudeHaptics.selection()
                showActionToast("已复制标题")
            } label: {
                Label("复制标题", systemImage: "doc.on.doc")
            }
            Button {
                UIPasteboard.general.string = session.id
                ClaudeHaptics.selection()
                showActionToast("已复制会话 ID")
            } label: {
                Label("复制会话 ID", systemImage: "doc.on.doc")
            }
            Divider()
            Button {
                performSessionAction {
                    try await codeStore.manageSession(id: session.id, action: archived ? "restore" : "archive")
                }
            } label: {
                Label(archived ? "取消归档" : "归档", systemImage: "archivebox")
            }
            .disabled(busy && !archived)
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }

        Button(role: .destructive) {
            sessionToTrash = session
        } label: {
            Label("删除", systemImage: "trash")
        }
        .disabled(busy)
    }

    private func finishSearch() {
        searchQuery = ""
        if let id = pendingSearchThreadID {
            pendingSearchThreadID = nil
            onOpenSession(id)
            return
        }
        if let session = pendingSearchSession {
            pendingSearchSession = nil
            onOpenSession(session.id)
        }
    }

    private func snooze(_ session: CodeSessionSummary, until date: Date) {
        performSessionAction {
            try await codeStore.organizeSession(id: session.id, action: "snooze", snoozedUntil: date)
        }
    }

    private func performSessionAction(
        successToast: String? = nil,
        _ work: @escaping () async throws -> Void
    ) {
        Task {
            do {
                try await work()
                if let successToast {
                    ClaudeHaptics.selection()
                    showActionToast(successToast)
                }
            } catch {
                managementError = error.localizedDescription
            }
        }
    }

    private func actionToastView(_ message: String) -> some View {
        Text(message)
            .font(BoardFont.sans(13, weight: .medium))
            .foregroundStyle(Color.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(ClaudePalette.heroDark, in: Capsule(style: .continuous))
            .shadow(color: Color.black.opacity(0.12), radius: 10, y: 4)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .allowsHitTesting(false)
    }

    private func showActionToast(_ message: String, duration: TimeInterval = 1.6) {
        actionToastTask?.cancel()
        withAnimation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85)) {
            actionToast = message
        }
        actionToastTask = Task {
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(reduceMotion ? nil : ClaudeMotion.quick) {
                    if actionToast == message {
                        actionToast = nil
                    }
                }
            }
        }
    }

    private func sessionTitle(_ session: CodeSessionSummary) -> String {
        session.title.isEmpty ? "未命名编程会话" : session.title
    }

    private var unconfiguredCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("连接你的 Mac 上的 T3")
                .font(BoardFont.sans(16, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
            Text("在 T3 里生成一次性配对码，扫码或填写后即可实时查看并审批会话。")
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .lineSpacing(3)
            Button {
                ClaudeHaptics.impact()
                openConnectors()
            } label: {
                Text("前往连接配对")
                    .font(BoardFont.sans(14.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(height: 38)
                    .background(BoardTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(18)
        .claudeCard()
    }

    private var emptyStateCard: some View {
        Group {
            if let error = codeStore.statusError, codeStore.sessions.isEmpty {
                ClaudeEmptyStateView(
                    icon: .wifi,
                    iconTint: BoardTheme.accent,
                    title: "无法连接电脑",
                    message: T3ClientError.sanitizeText(error),
                    style: .card,
                    primaryTitle: "重新连接",
                    primaryAction: { Task { await codeStore.refreshAll() } },
                    secondaryTitle: "检查连接设置",
                    secondaryAction: { openConnectors() }
                )
            } else if let projectFilter,
                      let option = projectOptions.first(where: { $0.id == projectFilter }) {
                ClaudeEmptyStateView(
                    icon: .folder,
                    title: "「\(option.title)」下暂无会话",
                    message: "可以切换其他项目，或点击右下角新建会话。",
                    style: .card,
                    primaryTitle: "新建会话",
                    primaryAction: { showsNewSession = true }
                )
            } else if !searchQuery.isEmpty {
                ClaudeEmptyStateView(
                    icon: .search,
                    title: "未找到匹配的会话",
                    message: "可以清空搜索关键词或切换其他项目。",
                    style: .card,
                    primaryTitle: "重置筛选",
                    primaryAction: {
                        searchQuery = ""
                        projectFilter = nil
                        isSearching = false
                    }
                )
            } else {
                ClaudeEmptyStateView(
                    icon: .code,
                    title: "暂无已同步的编程会话",
                    message: "点击右下角新建会话，或在 Mac 的 T3 中打开会话即可实时同步。",
                    style: .card,
                    primaryTitle: "新建会话",
                    primaryAction: { showsNewSession = true }
                )
            }
        }
    }

    private func statusPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(BoardFont.sans(11.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private func relativeTimeString(from raw: String) -> String {
        guard let date = ClaudeDateParser.parse(raw) else { return "" }
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600)) 小时前" }
        let days = Int(interval / 86400)
        if days < 7 { return "\(days) 天前" }
        return ClaudeDateParser.formatMonthDay(date)
    }
}


/// 独立 Equatable 会话行视图：无关状态变化（主机状态、其它项目 diff 等）时跳过未变更行的 body 重算。
private struct CodeSessionRowLabel: View, Equatable {
    let title: String
    let engine: String
    let engineDriver: String?
    let listStatus: String
    let unread: Bool
    let isRegeneratingTitle: Bool
    let errorText: String?
    let draftPreview: String?
    let project: CodeProject?
    let projectDisplayName: String
    let gitBranch: String?
    let addedLines: Int
    let removedLines: Int
    let subagentCount: Int
    let runningSubagentCount: Int
    let isPinned: Bool
    let isSnoozed: Bool
    let activityStartedAt: String?
    let updatedAt: String
    let surfaceColor: Color
    let colorScheme: ColorScheme

    var body: some View {
        let isRunningRow = listStatus == "working" || listStatus == "preparing"
        let isAttentionRow = ["approval", "input", "request"].contains(listStatus)
        let highlightRow = isRunningRow || isAttentionRow
        let rowTint = isAttentionRow ? ClaudePalette.claudeCoral : BoardTheme.accent
        let hasTrailingBadge = isRunningRow
            || isAttentionRow
            || listStatus == "waiting"
            || listStatus == "failed"
            || listStatus == "limited"
            || unread
            || isSnoozed

        return HStack(spacing: 12) {
            CodeHarnessIcon(engine: engine, driver: engineDriver)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if isRegeneratingTitle {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(ClaudePalette.secondaryInk)
                            .accessibilityLabel("正在生成标题")
                    } else if unread {
                        Circle()
                            .fill(BoardTheme.accent)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("未读")
                    }
                    Text(BoardFont.mixedSans(title, size: 16, weight: .medium))
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(isRegeneratingTitle ? ClaudePalette.secondaryInk : ClaudePalette.ink)
                        .lineLimit(1)
                    if !hasTrailingBadge {
                        Spacer(minLength: 0)
                    }
                }
                HStack(spacing: 4) {
                    if let errorText {
                        Text(errorText)
                            .lineLimit(1)
                    } else if let draftPreview {
                        Text("[草稿]")
                            .font(BoardFont.sans(12, weight: .semibold))
                            .foregroundStyle(BoardTheme.accent)
                        Text(draftPreview)
                            .lineLimit(1)
                    } else {
                        CodeProjectIconView(
                            project: project,
                            fallbackName: projectDisplayName,
                            size: 12
                        )
                        Text(projectDisplayName)
                            .lineLimit(1)
                        if let gitBranch, !gitBranch.isEmpty {
                            Text("·")
                                .foregroundStyle(ClaudePalette.placeholderInk)
                            Text(gitBranch)
                                .lineLimit(1)
                        }
                        if subagentCount > 0 {
                            Text("·")
                                .foregroundStyle(ClaudePalette.placeholderInk)
                            HStack(spacing: 3) {
                                if runningSubagentCount > 0 {
                                    Circle()
                                        .fill(BoardTheme.accent)
                                        .frame(width: 5, height: 5)
                                }
                                Text("\(subagentCount) 子代理")
                                    .lineLimit(1)
                            }
                            .foregroundStyle(runningSubagentCount > 0 ? BoardTheme.accent : ClaudePalette.secondaryInk)
                        }
                        if addedLines > 0 {
                            Text("+\(addedLines)")
                                .font(BoardFont.sans(11.5))
                                .foregroundStyle(ClaudePalette.statusGreen.opacity(0.72))
                        }
                        if removedLines > 0 {
                            Text("−\(removedLines)")
                                .font(BoardFont.sans(11.5))
                                .foregroundStyle(ClaudePalette.destructive.opacity(0.72))
                        }
                    }
                    if !hasTrailingBadge {
                        Spacer(minLength: 4)
                        Text(Self.relativeTimeString(from: updatedAt))
                            .font(BoardFont.sans(11.5))
                            .foregroundStyle(ClaudePalette.placeholderInk)
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
            }
            if hasTrailingBadge {
                Spacer(minLength: 4)
                HStack(spacing: 6) {
                    if isSnoozed {
                        ClaudeGlyph.history.sized(ClaudeGlyph.Size.inline)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .accessibilityLabel("已设提醒")
                    }
                    statusTrailing
                }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, highlightRow ? 6 : 0)
        .frame(minHeight: highlightRow ? 60 : 55)
        .background {
            let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
            shape.fill(surfaceColor)
            if highlightRow {
                shape
                    .fill(rowTint.opacity(colorScheme == .dark ? 0.13 : 0.08))
                    .overlay {
                        shape.strokeBorder(rowTint.opacity(colorScheme == .dark ? 0.30 : 0.20), lineWidth: 0.75)
                    }
            }
        }
        .padding(.vertical, highlightRow ? 2 : 0)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var statusTrailing: some View {
        switch listStatus {
        case "approval":
            pill("待审批", tint: ClaudePalette.claudeCoral)
        case "input":
            pill("待回答", tint: ClaudePalette.claudeCoral)
        case "request":
            pill("待确认", tint: ClaudePalette.claudeCoral)
        case "preparing":
            HStack(spacing: 5) {
                CodePulsingDot(color: BoardTheme.accent)
                Text("准备中")
                    .font(BoardFont.sans(11.5, weight: .semibold))
            }
            .foregroundStyle(BoardTheme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(BoardTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
            .accessibilityLabel("正在准备")
        case "working":
            HStack(spacing: 5) {
                CodePulsingDot(color: BoardTheme.accent)
                if let raw = activityStartedAt, !raw.isEmpty, let date = ClaudeDateParser.parse(raw) {
                    Text(date, style: .timer)
                        .font(BoardFont.mono(11.5, weight: .semibold))
                        .monospacedDigit()
                } else {
                    Text("运行中")
                        .font(BoardFont.sans(11.5, weight: .semibold))
                }
            }
            .foregroundStyle(BoardTheme.accent)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(BoardTheme.accent.opacity(colorScheme == .dark ? 0.22 : 0.12), in: Capsule())
            .accessibilityLabel("运行中")
        case "waiting":
            Text("等待中").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
        case "failed":
            ClaudeGlyph.alertCircle.sized(13)
                .font(.system(size: 13))
                .foregroundStyle(ClaudePalette.destructive)
                .accessibilityLabel("失败")
        case "limited":
            Text("限额").font(BoardFont.sans(12, weight: .medium)).foregroundStyle(ClaudePalette.claudeCoral)
        default:
            if unread {
                ClaudeGlyph.seal.sized(13)
                    .font(.system(size: 13))
                    .foregroundStyle(ClaudePalette.statusGreen)
                    .accessibilityLabel("已完成，未读")
            } else {
                Text(Self.relativeTimeString(from: updatedAt))
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.placeholderInk)
            }
        }
    }

    private func pill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(BoardFont.sans(11.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private static func relativeTimeString(from raw: String) -> String {
        guard let date = ClaudeDateParser.parse(raw) else { return "" }
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600)) 小时前" }
        let days = Int(interval / 86400)
        if days < 7 { return "\(days) 天前" }
        return ClaudeDateParser.formatMonthDay(date)
    }
}

struct CodeHarnessIcon: View {
    let engine: String
    var driver: String? = nil
    var size: CGFloat = 19

    var body: some View {
        Group {
            if let assetName = CodeHarnessIconAsset.assetName(engine: engine, driver: driver) {
                Image(assetName)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(ClaudePalette.ink)
            } else {
                ClaudeGlyph.code.sized(15).foregroundStyle(ClaudePalette.mutedInk)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct CodePulsingDot: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulsing = false

    var body: some View {
        ZStack {
            Circle()
                .fill(color.opacity(pulsing ? 0.16 : 0.42))
                .frame(width: 12, height: 12)
                .scaleEffect(pulsing ? 1.25 : 0.85)
            Circle()
                .fill(color)
                .frame(width: 6.5, height: 6.5)
        }
        .frame(width: 12, height: 12)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                pulsing = true
            }
        }
        .accessibilityHidden(true)
    }
}

private struct CodeConversationPreview: View {
    let store: CodeStore
    let session: CodeSessionSummary
    @State private var loadedItems: [CodeTimelineItem]?

    private var items: [CodeTimelineItem] {
        loadedItems ?? store.cachedPreview(for: session.id)
    }

    var body: some View {
        let messages = CodeTimelineItem.visiblePreviewMessages(in: items).suffix(4)
        ClaudeConversationPreview(title: session.title.isEmpty ? "未命名编程会话" : session.title) {
            if !messages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(messages) { item in
                            if item.role == "user" {
                                let previewText: String = {
                                    guard item.isAutomationMessage else { return item.text }
                                    let fallbackLine = item.text
                                        .components(separatedBy: .newlines)
                                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        .first { !$0.isEmpty } ?? ""
                                    let title = item.automationTitle ?? fallbackLine
                                    return title.isEmpty ? "自动化" : "自动化 · \(title)"
                                }()
                                Text(BoardFont.mixedSans(previewText, size: 14))
                                    .font(BoardFont.sans(14))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .padding(10)
                                    .background(ClaudePalette.warmSand, in: .rect(cornerRadius: 15))
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            } else {
                                ClaudeMarkdownView(text: String(item.text.prefix(900)))
                            }
                        }
                    }
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .scrollIndicators(.hidden)
                .scrollDisabled(true)
            } else if !session.preview.isEmpty {
                ClaudeMarkdownView(text: session.preview)
            } else if loadedItems == nil && store.isConfigured {
                ClaudeListSkeleton(count: 3, rowHeight: 47)
            } else {
                Text("暂无消息预览").font(BoardFont.sans(15)).foregroundStyle(ClaudePalette.secondaryInk)
            }
        } footer: {
            Text(session.engineDisplayName)
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
        .task(id: session.id) {
            guard store.cachedPreview(for: session.id).isEmpty else { return }
            loadedItems = await store.loadPreview(for: session.id)
        }
    }
}

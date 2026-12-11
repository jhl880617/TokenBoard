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
    @AppStorage(ClaudeFeaturePreference.codeVerbosePathKey) private var showVerbosePaths = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @State private var showGatewayDetails = false
    @State private var searchQuery = ""
    @Namespace private var searchTransition
    @State private var pendingSearchSession: CodeSessionSummary?
    @State private var pendingSearchThreadID: String?
    @State private var sessionToRename: CodeSessionSummary?
    @State private var sessionToTrash: CodeSessionSummary?
    @State private var renameTitle = ""
    @State private var managementError: String?
    private let searchSource = "code-search"
    @State private var createdSessionID: String?
    @State private var expandedShelves: Set<String> = []
    @State private var collapsedProjects: Set<String> = []
    @State private var showsArchived = false
    @State private var showsScheduledTasks = false
    @State private var projectFilter: String?
    @State private var showsProjects = false
    @State private var showsNewSession = false
    @State private var showsQRScanner = false
    @State private var showsLinkPairing = false
    @State private var showsPairing = false
    @State private var pairedCommandCopied = false

    private struct ProjectOption: Identifiable {
        let id: String
        let title: String
        let project: CodeProject?
        let isNoProject: Bool
    }

    private var projectOptions: [ProjectOption] {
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
        codeStore.sessions.filter { matches($0, project: projectFilter) }
    }

    private var sessionGroups: [SessionGroup] {
        let now = Date()
        var pinned: [CodeSessionSummary] = []
        var main: [CodeSessionSummary] = []
        var snoozed: [CodeSessionSummary] = []
        var settled: [CodeSessionSummary] = []
        for session in filteredSessions {
            if session.pinnedAt != nil {
                pinned.append(session)
            } else if let until = isoDate(session.snoozedUntil), until > now {
                snoozed.append(session)
            } else if session.settled == true {
                settled.append(session)
            } else {
                main.append(session)
            }
        }
        func byUpdated(_ items: [CodeSessionSummary]) -> [CodeSessionSummary] {
            items.sorted { $0.updatedAt > $1.updatedAt }
        }
        func bySnooze(_ items: [CodeSessionSummary]) -> [CodeSessionSummary] {
            items.sorted { ($0.snoozedUntil ?? "") < ($1.snoozedUntil ?? "") }
        }
        // 与 T3 一致：置顶常驻，稍后提醒与已结算默认收起；其余会话不再按项目分组。
        var groups: [SessionGroup] = []
        if !pinned.isEmpty {
            let ordered = pinned.sorted { ($0.pinOrderKey ?? "~", $0.updatedAt) < ($1.pinOrderKey ?? "~", $1.updatedAt) }
            groups.append(SessionGroup(id: "pinned", title: "置顶", sessions: ordered))
        }
        if !main.isEmpty {
            groups.append(SessionGroup(id: "main", title: "", sessions: byUpdated(main)))
        }
        if !snoozed.isEmpty {
            groups.append(SessionGroup(id: "snoozed", title: "稍后提醒", sessions: bySnooze(snoozed), collapsible: true, defaultCollapsed: true))
        }
        if !settled.isEmpty {
            groups.append(SessionGroup(id: "settled", title: "已结算", sessions: byUpdated(settled), collapsible: true, defaultCollapsed: true))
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
            Image(systemName: match.source == "user" ? "person" : "sparkles")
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

    private var hostDotColor: Color {
        if codeStore.hostStatus?.ok == true {
            return ClaudePalette.statusGreen
        }
        if codeStore.isRefreshing {
            return ClaudePalette.claudeCoral
        }
        return codeStore.isConfigured ? ClaudePalette.destructive : ClaudePalette.placeholderInk
    }

    var body: some View {
        Group {
            if codeStore.isConfigured {
                configuredBody
            } else {
                unconfiguredEmptyBody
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
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsPairing) {
            T3PairingSheet { codeStore.notifyConfigurationChanged() }
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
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
                projectPicker
                sessionsSection
            }
            .padding(.bottom, 28)
        }
        .refreshable {
            await codeStore.refreshAll()
        }
        .task {
            await codeStore.refreshAllIfAuto()
            #if DEBUG
            if CommandLine.arguments.contains("--debug-scheduled") { showsScheduledTasks = true }
            if CommandLine.arguments.contains("--debug-archived") { showsArchived = true }
            #endif
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            header
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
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
            Button("移入废纸篓", role: .destructive) {
                performSessionAction { try await codeStore.manageSession(id: session.id, action: "trash") }
            }
        } message: { session in
            Text("「\(sessionTitle(session))」将移入 Mac 废纸篓。")
        }
        .alert("会话操作未完成", isPresented: Binding(
            get: { managementError != nil }, set: { if !$0 { managementError = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(managementError ?? "")
        }
        .sheet(isPresented: $showsArchived) {
            CodeArchivedSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsScheduledTasks) {
            CodeScheduledTasksSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsProjects) {
            CodeProjectsSheet(store: codeStore)
                .presentationDetents([.large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
        }
        .sheet(isPresented: $showsNewSession, onDismiss: {
            guard let id = createdSessionID else { return }
            createdSessionID = nil
            onOpenSession(id)
        }) {
            CodeNewSessionSheet(store: codeStore, initialEngine: nil) { createdSessionID = $0 }
            .presentationDetents([.large])
            .presentationCornerRadius(32)
            .presentationDragIndicator(.visible)
            .presentationBackground(ClaudePalette.canvas)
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
                            ClaudeGlyph.code.sized(28)
                                .foregroundStyle(BoardTheme.accent)
                        }
                        .accessibilityHidden(true)

                        Text("一次扫码，全部连好")
                            .font(BoardFont.sans(23, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)

                        Text("在 Mac 的「终端」运行一条命令，\n用 TokenBoard 扫一下终端里的二维码。")
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3.5)
                            .padding(.horizontal, 12)
                    }

                    VStack(alignment: .leading, spacing: 14) {
                        onboardingStep(
                            number: 1,
                            title: "在 Mac 打开「终端」",
                            detail: "输入下面这行命令，终端会显示配对二维码"
                        )
                        commandPill
                        onboardingStep(
                            number: 2,
                            title: "用 TokenBoard 扫描二维码",
                            detail: "用量、Chat 与 Code 一次性连上，不用再单独配对 T3"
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
                        scanTitle: "扫码连接 Mac", linkTitle: "粘贴链接配对",
                        onScan: { showsQRScanner = true }, onPaste: { showsLinkPairing = true }
                    )
                    .frame(maxWidth: 280)
                    .padding(.top, 24)

                    Button {
                        ClaudeHaptics.impact()
                        showsPairing = true
                    } label: {
                        Text("T3 已单独开好？手动配对 T3")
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
        .safeAreaInset(edge: .top, spacing: 0) {
            ClaudeFloatingHeaderBar(title: "Code", leading: .menu(onOpenSidebar)) {
                ClaudeCircleIconButton(accessibilityLabel: "打开设置与连接器") {
                    ClaudeHaptics.impact()
                    openConnectors()
                } label: {
                    ClaudeGlyph.sliders.sized(17)
                        .foregroundStyle(ClaudePalette.iconInk)
                }
            }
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

    private var commandPill: some View {
        Button {
            UIPasteboard.general.string = "tbcode link"
            ClaudeHaptics.impact()
            pairedCommandCopied = true
            Task {
                try? await Task.sleep(for: .seconds(1.6))
                pairedCommandCopied = false
            }
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "terminal")
                    .font(.system(size: 13, weight: .medium))
                Text("tbcode link")
                    .font(.system(size: 14, weight: .medium, design: .monospaced))
                Spacer(minLength: 0)
                Text(pairedCommandCopied ? "已复制" : "复制")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(pairedCommandCopied ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
            }
            .foregroundStyle(ClaudePalette.ink)
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(ClaudePalette.composerPlusFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func handleGatewayPaired() {
        ClaudeHaptics.impact()
    }

    private var header: some View {
        ClaudeFloatingHeaderBar(leading: .menu(onOpenSidebar)) {
            ClaudeCircleIconButton(accessibilityLabel: "搜索编程会话") {
                ClaudeHaptics.impact()
                isSearching = true
            } label: {
                ClaudeGlyph.search.sized(17)
                    .foregroundStyle(ClaudePalette.iconInk)
            }
            .claudeZoomSearchSource(
                id: searchSource, namespace: searchTransition, color: ClaudePalette.canvas, showsRestingFill: false
            )
        }
    }

    @ViewBuilder
    private var deviceSection: some View {
        Text("设备")
            .font(BoardFont.sans(13.5))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.horizontal, 24)
            .padding(.bottom, 10)

        Button {
            ClaudeHaptics.impact()
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                showGatewayDetails.toggle()
            }
        } label: {
            HStack(spacing: 12) {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "laptopcomputer")
                        .font(.system(size: 18, weight: .regular))
                        .foregroundStyle(ClaudePalette.mutedInk)
                        .frame(width: 24, height: 24)
                    Circle()
                        .fill(hostDotColor)
                        .frame(width: 7.5, height: 7.5)
                        .offset(x: 2, y: 1)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(deviceDisplayName)
                        .font(BoardFont.sans(17))
                        .foregroundStyle(ClaudePalette.ink)
                    if let status = codeStore.hostStatus {
                        let readyCount = status.engines.filter(\.ready).count
                        Text(readyCount > 0 ? "\(readyCount) 个引擎就绪 · 点击展开" : "主机在线 · 点击展开")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    } else if codeStore.isRefreshing {
                        Text("正在检测主机与链路…")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    } else {
                        Text(codeStore.isConfigured ? "离线 · 点击排查" : "未连接 T3 · 点击配置")
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if let pending = codeStore.hostStatus?.pendingApprovals, pending > 0 {
                        statusPill("\(pending) 待审批", tint: ClaudePalette.claudeCoral)
                    } else if let running = codeStore.hostStatus?.runningSessions, running > 0 {
                        statusPill("\(running) 运行中", tint: ClaudePalette.statusGreen)
                    }
                }
            }
            .padding(.horizontal, 24)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)

        if showGatewayDetails {
            deviceDetailCard
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 6)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
        }
    }

    private var deviceDetailCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = codeStore.statusError, !error.isEmpty {
                Text(error)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.destructive)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                ClaudeDivider(leading: 16, trailing: 16)
            }

            if let status = codeStore.hostStatus {
                let engines = status.engines.filter(\.installed)
                ForEach(Array(engines.enumerated()), id: \.element.id) { index, engine in
                    HStack(spacing: 10) {
                        Circle()
                            .fill(engine.ready ? ClaudePalette.statusGreen : (engine.installed ? ClaudePalette.claudeCoral : ClaudePalette.placeholderInk))
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(engine.label)
                                    .font(BoardFont.sans(14.5, weight: .medium))
                                    .foregroundStyle(ClaudePalette.ink)
                                if let version = engine.version, !version.isEmpty {
                                    Text("v\(version)")
                                        .font(BoardFont.mono(11.5))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                            }
                            Text(engine.note)
                                .font(BoardFont.sans(12))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 6)
                        Text(engine.ready ? "正常" : "未就绪")
                            .font(BoardFont.sans(11.5, weight: .medium))
                            .foregroundStyle(engine.ready ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                Capsule().fill(engine.ready ? ClaudePalette.statusGreen.opacity(0.12) : ClaudePalette.composerPlusFill)
                            )
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)

                    if index + 1 < engines.count || showVerbosePaths {
                        ClaudeDivider(leading: 16, trailing: 16)
                    }
                }

                if showVerbosePaths {
                    VStack(alignment: .leading, spacing: 6) {
                        if !T3Settings.baseURLText.isEmpty {
                            routeInfoRow(label: "T3 地址", value: T3Settings.baseURLText)
                        }
                        if let lanIp = status.lanIp, !lanIp.isEmpty {
                            routeInfoRow(label: "局域网", value: "http://\(lanIp):3773")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    ClaudeDivider(leading: 16, trailing: 16)
                }
            }

            HStack(spacing: 0) {
                Button {
                    ClaudeHaptics.impact()
                    Task { await codeStore.refreshAll() }
                } label: {
                    Label(codeStore.isRefreshing ? "刷新中…" : "刷新状态", systemImage: "arrow.clockwise")
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(codeStore.isRefreshing)

                Rectangle()
                    .fill(ClaudePalette.separator)
                    .frame(width: 0.5, height: 22)

                Button {
                    ClaudeHaptics.impact()
                    openConnectors()
                } label: {
                    Label("连接与配对", systemImage: "link")
                        .font(BoardFont.sans(14, weight: .medium))
                        .foregroundStyle(BoardTheme.accent)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .claudeCard()
    }

    @ViewBuilder
    private var projectPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                projectChip(id: nil, label: "全部项目", count: codeStore.sessions.filter { matches($0, project: nil) }.count, option: nil)
                ForEach(projectOptions) { option in
                    projectChip(
                        id: option.id,
                        label: option.title,
                        count: codeStore.sessions.filter { matches($0, project: option.id) }.count,
                        option: option
                    )
                }
            }
            .padding(.horizontal, 24)
            .contextMenu {
                Button {
                    ClaudeHaptics.impact()
                    showsProjects = true
                } label: {
                    Label("管理项目", systemImage: "folder")
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func projectChip(id: String?, label: String, count: Int, option: ProjectOption?) -> some View {
        let selected = projectFilter == id
        return Button {
            guard !selected else { return }
            ClaudeHaptics.impact()
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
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
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 12.5, weight: .medium))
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
        HStack(spacing: 8) {
            Text(sectionTitle)
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Spacer()
            if !filteredSessions.isEmpty {
                Text("\(filteredSessions.count) 个")
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.placeholderInk)
            }
            Menu {
                Button("已归档 \(codeStore.sessions.filter { $0.archived == true }.count)", systemImage: "archivebox") {
                    ClaudeHaptics.impact()
                    showsArchived = true
                }
                Button("定时任务", systemImage: "clock.arrow.circlepath") {
                    ClaudeHaptics.impact()
                    showsScheduledTasks = true
                }
                Button("管理项目", systemImage: "folder") {
                    ClaudeHaptics.impact()
                    showsProjects = true
                }
                Divider()
                Button("扫码配对 T3", systemImage: "qrcode.viewfinder") {
                    ClaudeHaptics.impact()
                    showsQRScanner = true
                }
                Button("输入配对码", systemImage: "number") {
                    ClaudeHaptics.impact()
                    showsPairing = true
                }
                Button("刷新主机与会话", systemImage: "arrow.clockwise") {
                    ClaudeHaptics.impact()
                    Task { await codeStore.refreshAll() }
                }
                Button("网络与配对设置", systemImage: "network") {
                    ClaudeHaptics.impact()
                    openConnectors()
                }
            } label: {
                ClaudeGlyph.more.sized(15)
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .menuOrder(.fixed)
            .accessibilityLabel("会话管理")
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 12)

        if !codeStore.isConfigured {
            unconfiguredCard
                .padding(.horizontal, 20)
        } else if filteredSessions.isEmpty {
            emptyStateCard.padding(.horizontal, 20)
        } else if projectFilter == nil {
            ForEach(sessionGroups) { group in
                if group.id == "main" {
                    sessionList(group.sessions)
                } else {
                    groupHeader(group)
                    if isExpanded(group) {
                        sessionList(group.sessions)
                    }
                }
            }
        } else {
            sessionList(filteredSessions)
        }
    }

    @ViewBuilder
    private func groupHeader(_ group: SessionGroup) -> some View {
        let expanded = isExpanded(group)
        Button {
            guard group.collapsible else { return }
            ClaudeHaptics.impact()
            if expanded {
                if group.defaultCollapsed {
                    expandedShelves.remove(group.id)
                } else {
                    collapsedProjects.insert(group.id)
                }
            } else if group.defaultCollapsed {
                expandedShelves.insert(group.id)
            } else {
                collapsedProjects.remove(group.id)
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
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .font(BoardFont.sans(12.5, weight: .medium))
            .foregroundStyle(ClaudePalette.placeholderInk)
            .lineLimit(1)
            .padding(.horizontal, 24)
            .padding(.top, 14)
            .padding(.bottom, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sectionTitle: String {
        guard let projectFilter, let option = projectOptions.first(where: { $0.id == projectFilter }) else {
            return "最近会话"
        }
        return "\(option.title) · 最近会话"
    }

    private func sessionList(_ sessions: [CodeSessionSummary]) -> some View {
        LazyVStack(spacing: 1) {
            ForEach(sessions) { session in
                sessionRow(session)
            }
        }
        .padding(.horizontal, 20)
    }

    private func sessionRow(_ session: CodeSessionSummary) -> some View {
        let items = codeStore.cachedPreview(for: session.id)
        return ClaudeContextMenuHost(
            content: Button {
                ClaudeHaptics.impact()
                onOpenSession(session.id)
            } label: {
                sessionRowLabel(session)
            }
            .buttonStyle(.plain),
            background: ClaudePalette.canvas,
            preview: {
                let controller = UIHostingController(rootView: CodeConversationPreview(session: session, items: items))
                controller.view.backgroundColor = .clear
                controller.preferredContentSize = CGSize(width: 340, height: 432)
                return controller
            },
            removesLiftShadow: true
        ) {
            sessionMenu(session)
        }
    }

    /// 与 T3 的 shouldRecedeThreadListRow 一致：已读或进行中的行退到背景里。
    private func isExpanded(_ group: SessionGroup) -> Bool {
        guard group.collapsible else { return true }
        return group.defaultCollapsed ? expandedShelves.contains(group.id) : !collapsedProjects.contains(group.id)
    }

    private func rowSubtitleError(_ session: CodeSessionSummary) -> String? {
        let status = session.listStatus ?? "ready"
        guard status == "failed" || status == "limited",
              let error = session.lastError, !error.isEmpty else { return nil }
        return error
    }

    private func projectFor(_ session: CodeSessionSummary) -> CodeProject? {
        guard let projectId = session.projectId else { return nil }
        return codeStore.projects.first { $0.id == projectId }
    }

    private func projectDisplayName(_ session: CodeSessionSummary) -> String {
        if let project = projectFor(session) { return project.displayTitle }
        if session.projectName == "No project" { return "无项目" }
        return session.projectName.isEmpty ? "未归属项目" : session.projectName
    }

    /// 分组标题前的状态点，取组内最高优先级状态（红失败/限额、黄待处理、绿未读、蓝运行中）。
    private func groupDotColor(_ group: SessionGroup) -> Color? {
        let statuses = group.sessions.map { $0.listStatus ?? "ready" }
        if statuses.contains(where: { $0 == "failed" || $0 == "limited" }) { return ClaudePalette.destructive }
        if statuses.contains(where: { ["approval", "input", "request"].contains($0) }) { return ClaudePalette.claudeCoral }
        if group.sessions.contains(where: { $0.unread == true }) { return ClaudePalette.statusGreen }
        if statuses.contains(where: { ["working", "preparing"].contains($0) }) { return BoardTheme.accent }
        return nil
    }

    private func sessionRowLabel(_ session: CodeSessionSummary) -> some View {
        HStack(spacing: 12) {
            CodeHarnessIcon(engine: session.engine)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if session.unread == true {
                        Circle()
                            .fill(BoardTheme.accent)
                            .frame(width: 7, height: 7)
                            .accessibilityLabel("未读")
                    }
                    Text(BoardFont.mixedSans(sessionTitle(session), size: 16, weight: .medium))
                        .font(BoardFont.sans(16, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                }
                HStack(spacing: 4) {
                    if let error = rowSubtitleError(session) {
                        Text(error)
                            .lineLimit(1)
                    } else {
                        CodeProjectIconView(
                            project: projectFor(session),
                            fallbackName: projectDisplayName(session),
                            size: 12
                        )
                        Text(projectDisplayName(session))
                            .lineLimit(1)
                        if let branch = session.gitBranch, !branch.isEmpty {
                            Text("·")
                                .foregroundStyle(ClaudePalette.placeholderInk)
                            Text(branch)
                                .lineLimit(1)
                        }
                        if session.gitAdded > 0 { Text("+\(session.gitAdded)").foregroundStyle(ClaudePalette.statusGreen) }
                        if session.gitRemoved > 0 { Text("−\(session.gitRemoved)").foregroundStyle(ClaudePalette.destructive) }
                    }
                }
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                if session.pinnedAt != nil {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .accessibilityLabel("已置顶")
                }
                if session.snoozedUntil != nil {
                    Image(systemName: "clock")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .accessibilityLabel("已设提醒")
                }
                statusTrailing(session)
            }
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 55)
        .contentShape(Rectangle())
    }

    /// 行尾状态，文案与优先级照 T3 的 resolveThreadListStatus。
    @ViewBuilder
    private func statusTrailing(_ session: CodeSessionSummary) -> some View {
        switch session.listStatus ?? (session.awaitingApproval ? "approval" : session.running ? "working" : "ready") {
        case "approval":
            statusPill("待审批", tint: ClaudePalette.claudeCoral)
        case "input":
            statusPill("待回答", tint: ClaudePalette.claudeCoral)
        case "request":
            statusPill("待确认", tint: ClaudePalette.claudeCoral)
        case "preparing":
            Text("准备中").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
        case "working":
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini).accessibilityLabel("运行中")
                if let date = isoDate(session.activityStartedAt) {
                    Text(date, style: .timer)
                        .font(BoardFont.mono(11))
                        .monospacedDigit()
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
        case "waiting":
            Text("等待中").font(BoardFont.sans(12)).foregroundStyle(ClaudePalette.secondaryInk)
        case "failed":
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(ClaudePalette.destructive)
                .accessibilityLabel("失败")
        case "limited":
            Text("限额").font(BoardFont.sans(12, weight: .medium)).foregroundStyle(ClaudePalette.claudeCoral)
        default:
            if session.unread == true {
                Image(systemName: "checkmark.circle.fill")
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
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }

    private func sessionMenu(_ session: CodeSessionSummary) -> UIMenu {
        let busy = session.running || session.awaitingApproval || session.activeClients > 0
        let archived = session.archived == true
        let pinned = session.pinnedAt != nil
        let snoozed = session.snoozedUntil != nil
        let settled = session.settled == true
        var actions: [UIMenuElement] = [
            UIAction(title: "打开会话", image: ClaudeGlyph.menuImage("Chats")) { _ in onOpenSession(session.id) },
            UIAction(title: "复制标题", image: ClaudeGlyph.menuImage("Copy")) { _ in
                UIPasteboard.general.string = sessionTitle(session)
            },
            UIAction(title: "重命名", image: ClaudeGlyph.menuImage("Rename")) { _ in
                renameTitle = sessionTitle(session)
                sessionToRename = session
            },
            UIAction(title: pinned ? "取消置顶" : "置顶", image: UIImage(systemName: pinned ? "pin.slash" : "pin")) { _ in
                performSessionAction {
                    try await codeStore.organizeSession(id: session.id, action: pinned ? "unpin" : "pin")
                }
            },
            UIMenu(title: "稍后提醒", image: UIImage(systemName: "clock"), children: [
                UIAction(title: "1 小时后") { _ in snooze(session, until: Date().addingTimeInterval(3600)) },
                UIAction(title: "今晚 20:00") { _ in snooze(session, until: snoozeDate(dayOffset: 0, hour: 20)) },
                UIAction(title: "明天上午 9:00") { _ in snooze(session, until: snoozeDate(dayOffset: 1, hour: 9)) },
            ] + (snoozed ? [
                UIAction(title: "取消提醒", attributes: .destructive) { _ in
                    performSessionAction {
                        try await codeStore.organizeSession(id: session.id, action: "unsnooze")
                    }
                }
            ] : [])),
            UIAction(title: "标为未读", image: UIImage(systemName: "envelope.badge")) { _ in
                performSessionAction { try await codeStore.organizeSession(id: session.id, action: "mark_unread") }
            },
            UIAction(title: settled ? "取消结算" : "结算", image: UIImage(systemName: "checkmark.circle")) { _ in
                performSessionAction {
                    try await codeStore.organizeSession(id: session.id, action: settled ? "unsettle" : "settle")
                }
            },
            UIAction(title: archived ? "取消归档" : "归档", image: ClaudeGlyph.menuImage("Archive"),
                     attributes: busy && !archived ? .disabled : []) { _ in
                performSessionAction { try await codeStore.manageSession(id: session.id, action: archived ? "restore" : "archive") }
            }
        ]
        if session.engine == "pi" {
            actions.append(UIAction(title: "删除", image: ClaudeGlyph.menuImage("Trash"),
                                    attributes: busy ? [.destructive, .disabled] : .destructive) { _ in
                sessionToTrash = session
            })
        }
        return UIMenu(children: actions)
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

    private func snoozeDate(dayOffset: Int, hour: Int) -> Date {
        let calendar = Calendar.current
        let base = calendar.date(byAdding: .day, value: dayOffset, to: Date()) ?? Date()
        return calendar.date(bySettingHour: hour, minute: 0, second: 0, of: base) ?? base
    }

    private func performSessionAction(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() }
            catch { managementError = error.localizedDescription }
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
                Text("前往连接器配对")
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
        VStack(alignment: .leading, spacing: 10) {
            if let error = codeStore.statusError, codeStore.sessions.isEmpty {
                Text("暂时无法载入会话")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text(error)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Button("重新连接") { Task { await codeStore.refreshAll() } }
                    .font(BoardFont.sans(14, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
            } else if let projectFilter,
                      let option = projectOptions.first(where: { $0.id == projectFilter }) {
                Text("「\(option.title)」下没有会话")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("换一个项目，或点右下角「新建会话」。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            } else if !searchQuery.isEmpty {
                Text("没有符合当前条件的会话")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("可以清空搜索关键词或切换项目。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Button("重置筛选条件") {
                    ClaudeHaptics.impact()
                    searchQuery = ""
                    projectFilter = nil
                    isSearching = false
                }
                .font(BoardFont.sans(14, weight: .medium))
                .foregroundStyle(BoardTheme.accent)
            } else {
                Text("暂无已同步的编程会话")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("点击右下角「新建会话」，或在 Mac 的 T3 里打开一个会话，这里会实时同步。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineSpacing(3)
            }
        }
        .padding(18)
        .claudeCard()
    }

    private func statusPill(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(BoardFont.sans(11.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(tint.opacity(0.14)))
    }

    private func routeInfoRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(BoardFont.sans(12, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .frame(width: 56, alignment: .leading)
            Text(value)
                .font(BoardFont.mono(11.5))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func relativeTimeString(from raw: String) -> String {
        guard let date = ClaudeDateParser.parse(raw) else { return "" }
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 { return "刚刚" }
        if interval < 3600 { return "\(Int(interval / 60)) 分钟前" }
        if interval < 86400 { return "\(Int(interval / 3600)) 小时前" }
        let days = Int(interval / 86400)
        if days < 7 { return "\(days) 天前" }
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        return formatter.string(from: date)
    }
}


struct CodeHarnessIcon: View {
    let engine: String
    var size: CGFloat = 19
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Group {
            switch CodeHarness(rawValue: engine) {
            case .pi: Image("CodeHarnessPi").resizable().scaledToFit()
            case .codex: Image("CodeHarnessCodex").resizable().scaledToFit()
            case .antigravity: Image("CodeHarnessAntigravity").resizable().scaledToFit()
            case .grok:
                Image("BrandGrok").renderingMode(.template).resizable().scaledToFit()
                    .foregroundStyle(colorScheme == .dark ? Color.white : Color.black)
            default: ClaudeGlyph.code.sized(16).foregroundStyle(ClaudePalette.mutedInk)
            }
        }
        .frame(width: size, height: size)
    }
}

private struct CodeConversationPreview: View {
    let session: CodeSessionSummary
    let items: [CodeTimelineItem]

    var body: some View {
        let messages = items.filter { ($0.role == "user" || $0.role == "assistant") && !$0.text.isEmpty }.suffix(4)
        ClaudeConversationPreview(title: session.title.isEmpty ? "未命名编程会话" : session.title) {
            if !messages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        ForEach(messages) { item in
                            if item.role == "user" {
                                Text(BoardFont.mixedSans(item.text, size: 15))
                                    .font(BoardFont.sans(15))
                                    .padding(12)
                                    .background(ClaudePalette.warmSand, in: .rect(cornerRadius: 18))
                                    .frame(maxWidth: .infinity, alignment: .trailing)
                            } else {
                                ClaudeMarkdownView(text: String(item.text.prefix(1200)))
                            }
                        }
                    }
                }
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .scrollIndicators(.hidden)
                .scrollDisabled(true)
            } else if !session.preview.isEmpty {
                ClaudeMarkdownView(text: session.preview)

            } else {
                Text("暂无消息预览").font(BoardFont.sans(15)).foregroundStyle(ClaudePalette.secondaryInk)
            }
        } footer: {
            Text(session.engineDisplayName)
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
    }
}

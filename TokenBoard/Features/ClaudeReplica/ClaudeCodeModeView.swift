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
    @State private var sessionFilter: CodeSessionFilter = .all
    @State private var engineFilter = "all"
    @State private var showsProjects = false
    @State private var showsNewSession = false
    @State private var showsQRScanner = false
    @State private var showsPairing = false
    @State private var pairingError: String?

    private enum CodeSessionFilter: String, CaseIterable, Identifiable {
        case all = "全部会话"
        case running = "运行中"
        case awaiting = "待审批"
        case archived = "已归档"

        var id: String { rawValue }
    }

    private struct EngineOption: Identifiable {
        let id: String
        let label: String
    }

    private var engineOptions: [EngineOption] {
        var seen: Set<String> = ["all"]
        var options = [EngineOption(id: "all", label: "全部")]
        for engine in codeStore.hostStatus?.engines ?? [] where seen.insert(engine.engine).inserted {
            options.append(EngineOption(id: engine.engine, label: engine.label))
        }
        for session in codeStore.sessions where seen.insert(session.engine).inserted {
            options.append(EngineOption(id: session.engine, label: session.engineDisplayName))
        }
        return options
    }

    private var filteredSessions: [CodeSessionSummary] {
        codeStore.sessions.filter { session in
            guard engineFilter == "all" || session.engine == engineFilter else { return false }
            if sessionFilter == .archived { return session.archived == true }
            guard session.archived != true else { return false }
            switch sessionFilter {
            case .all: return true
            case .running: return session.running
            case .awaiting: return session.awaitingApproval
            case .archived: return false
            }
        }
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
            GenericQRScannerSheet(
                title: "对准 T3 的配对二维码",
                subtitle: "扫码后自动连接"
            ) { scanned in
                pair(scanned: scanned)
            }
        }
        .sheet(isPresented: $showsPairing) {
            T3PairingSheet { codeStore.notifyConfigurationChanged() }
                .environment(\.colorScheme, colorScheme)
                .presentationDetents([.medium, .large])
                .presentationCornerRadius(32)
                .presentationDragIndicator(.visible)
                .presentationBackground(ClaudePalette.canvas)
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
                projectsRow
                harnessPicker
                sessionsSection
            }
            .padding(.bottom, 28)
        }
        .refreshable {
            await codeStore.refreshAll()
        }
        .task {
            await codeStore.refreshAllIfAuto()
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
            CodeNewSessionSheet(store: codeStore, initialEngine: engineFilter == "all" ? nil : engineFilter) { createdSessionID = $0 }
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

                        Text("连接你的 Mac")
                            .font(BoardFont.sans(23, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)

                        Text("在 Mac 的 T3 里生成一次性配对码，\n扫码或手动填写即可同步会话与审批。")
                            .font(BoardFont.sans(14.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .multilineTextAlignment(.center)
                            .lineSpacing(3.5)
                            .padding(.horizontal, 12)
                    }

                    CodePairingActions(
                        scanTitle: "扫码配对", linkTitle: "输入配对码",
                        onScan: { showsQRScanner = true }, onPaste: { showsPairing = true }
                    )
                    .frame(maxWidth: 280)
                    .padding(.top, 28)

                    if let pairingError {
                        Text(pairingError)
                            .font(BoardFont.sans(12.5))
                            .foregroundStyle(ClaudePalette.destructive)
                            .multilineTextAlignment(.center)
                            .padding(.top, 10)
                    }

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
                    .padding(.top, 10)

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

    private func pair(scanned: String) {
        guard let parsed = T3PairingLink.parse(scanned) else {
            pairingError = "无法识别这个二维码，请对准 T3 的配对二维码。"
            return
        }
        let address = parsed.address ?? T3Settings.baseURLText
        guard !address.isEmpty else {
            pairingError = "二维码里没有 Mac 地址，请先手动填写一次。"
            return
        }
        pairingError = nil
        Task {
            do {
                try await T3Settings.pair(baseURL: address, code: parsed.code)
                ClaudeHaptics.impact()
                codeStore.notifyConfigurationChanged()
            } catch {
                pairingError = error.localizedDescription
            }
        }
    }

    private var header: some View {
        ClaudeFloatingHeaderBar(leading: .menu(onOpenSidebar)) {
            ClaudeJoinedCapsule {
                Button {
                    ClaudeHaptics.impact()
                    isSearching = true
                } label: {
                    ClaudeGlyph.search.sized(16.5)
                        .foregroundStyle(ClaudePalette.iconInk)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("搜索编程会话")
                .claudeZoomSearchSource(
                    id: searchSource, namespace: searchTransition, color: ClaudePalette.canvas, showsRestingFill: false
                )
            } trailing: {
                Menu {
                Picker("筛选会话", selection: $sessionFilter) {
                    ForEach(CodeSessionFilter.allCases) { item in
                        Text(item.rawValue).tag(item)
                    }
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
                    ClaudeGlyph.filter.sized(16.5)
                        .foregroundStyle(ClaudePalette.iconInk)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .contentShape(Rectangle())
                }
                .menuOrder(.fixed)
                .accessibilityLabel("筛选与刷新编程会话")
            }
        }
    }

    @ViewBuilder
    private var projectsRow: some View {
        Button {
            ClaudeHaptics.impact()
            showsProjects = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .frame(width: 24, height: 24)
                Text("项目")
                    .font(BoardFont.sans(17))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 8)
                Text("\(codeStore.projects.count)")
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                ClaudeGlyph.forward.sized(12)
                    .foregroundStyle(ClaudePalette.placeholderInk)
            }
            .padding(.horizontal, 24)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("项目管理")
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

                    Text(codeStore.activeRouteLabel)
                        .font(BoardFont.sans(11.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(ClaudePalette.composerPlusFill))

                    ClaudeGlyph.down.sized(14)
                        .rotationEffect(.degrees(showGatewayDetails ? 180 : 0))
                        .foregroundStyle(ClaudePalette.secondaryInk)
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
                ForEach(Array(status.engines.enumerated()), id: \.element.id) { index, engine in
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
                        Text(engine.ready ? "已接入" : (engine.installed ? "未就绪" : "未安装"))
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

                    if index + 1 < status.engines.count || showVerbosePaths {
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
    private var harnessPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(engineOptions) { option in
                    let selected = option.id == engineFilter
                    Button {
                        guard !selected else { return }
                        ClaudeHaptics.impact()
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                            engineFilter = option.id
                        }
                    } label: {
                        HStack(spacing: 6) {
                            if option.id != "all" {
                                CodeHarnessIcon(engine: option.id, size: 14)
                                    .accessibilityHidden(true)
                            }
                            Text(option.label)
                                .font(BoardFont.sans(13, weight: selected ? .semibold : .medium))
                                .fixedSize()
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
                    .accessibilityIdentifier("code.engine.\(option.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal, 24)
        }
        .scrollIndicators(.hidden)
    }

    @ViewBuilder
    private var sessionsSection: some View {
        HStack(spacing: 8) {
            Text(sessionFilter == .all ? "最近会话" : "最近会话 · \(sessionFilter.rawValue)")
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
            Spacer()
            if !filteredSessions.isEmpty {
                Text("\(filteredSessions.count) 个")
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.placeholderInk)
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 12)

        if !codeStore.isConfigured {
            unconfiguredCard
                .padding(.horizontal, 20)
        } else if filteredSessions.isEmpty {
            emptyStateCard.padding(.horizontal, 20)
        } else {
            LazyVStack(spacing: 1) {
                ForEach(filteredSessions) { session in
                    sessionRow(session)
                }
            }
            .padding(.horizontal, 20)
        }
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
                HStack(spacing: 5) {
                    Text([session.projectName, session.gitBranch].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .lineLimit(1)
                    if session.gitAdded > 0 { Text("+\(session.gitAdded)").foregroundStyle(ClaudePalette.statusGreen) }
                    if session.gitRemoved > 0 { Text("−\(session.gitRemoved)").foregroundStyle(ClaudePalette.destructive) }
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
                if session.awaitingApproval {
                    statusPill("待审批", tint: ClaudePalette.claudeCoral)
                } else if session.running {
                    ProgressView().controlSize(.mini).accessibilityLabel("运行中")
                } else {
                    Text(relativeTimeString(from: session.updatedAt))
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.placeholderInk)
                }
            }
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 55)
        .contentShape(Rectangle())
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
            } else if engineFilter != "all",
                      let engine = codeStore.hostStatus?.engines.first(where: { $0.engine == engineFilter }),
                      !engine.ready {
                Text("\(engine.label) 尚未就绪")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("T3 当前没有启用这个引擎。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            } else if !searchQuery.isEmpty || sessionFilter != .all || engineFilter != "all" {
                Text("没有符合当前条件的会话")
                    .font(BoardFont.sans(16, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                Text("可以清空搜索关键词或切换为「全部会话」。")
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                Button("重置筛选条件") {
                    ClaudeHaptics.impact()
                    searchQuery = ""
                    sessionFilter = .all
                    engineFilter = "all"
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

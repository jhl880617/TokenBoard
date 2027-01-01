import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ClaudeBrowseView: View {
    let store: ClaudeChatStore
    let page: ClaudeReplicaMode
    var push: (@escaping () -> Void) -> Void
    var openSidebar: () -> Void
    var goBack: () -> Void
    @Binding var sessionFilter: ClaudeSessionFilter
    @Binding var selecting: Bool
    @Binding var isProjectSearching: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight
    @FocusState private var searchFocused: Bool
    @State private var searching = false
    @State private var query = ""
    @State private var showArchivedProjects = false
    @State private var selectedSessions: Set<String> = []
    @State private var activeProjectSheet: ProjectSheetKind?

    private enum ProjectSheetKind: Int, Identifiable {
        case files, instructions, memory
        var id: Int { rawValue }
    }

    private var searchQuery: String {
        guard searching, !selecting else { return "" }
        return query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var searchText: Binding<String> {
        Binding {
            query
        } set: { text in
            if searching && !selecting { query = text }
        }
    }

    private var project: ClaudeChatProject? {
        store.projects.first { $0.id == page.projectID }
    }

    private var title: String {
        switch page {
        case .recent: "最近"
        case .projects: "项目"
        case .project: project?.title ?? "项目"
        default: "最近"
        }
    }

    private var hasBack: Bool {
        if page == .recent { return true }
        if case .project(_, fromList: true) = page { return true }
        return false
    }

    private var sessions: [ClaudeChatSession] {
        store.sessions.filter { session in
            if let projectID = page.projectID {
                return store.projectID(for: session) == projectID && !store.isArchived(session)
            }
            switch sessionFilter {
            case .all: return !store.isArchived(session)
            case .pinned: return store.isPinned(session) && !store.isArchived(session)
            case .archived: return store.isArchived(session)
            }
        }
        .filter { matches(store.displayTitle(for: $0)) }
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    if page == .projects && searching {
                        ClaudeSearchBar(
                            query: $query,
                            placeholder: "搜索项目",
                            returnKeyType: .search,
                            autofocus: true,
                            closeAccessibilityLabel: "关闭搜索",
                            onDismiss: dismissSearch
                        )
                        .padding(.horizontal, 20)
                        .padding(.top, 4)
                        .padding(.bottom, 10)
                        .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if let project { projectActionsBar(for: project) }
                }
                .animation(reduceMotion ? nil : ClaudeMotion.smooth, value: searching)
            }
            .navigationTitle(page == .projects ? "" : title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .background {
                if hasBack {
                    ClaudeInteractivePopEnabler(enabled: true)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if hasBack {
                        Button {
                            ClaudeHaptics.impact()
                            goBack()
                        } label: {
                            ClaudeGlyph.back.sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.iconInk)
                        }
                        .accessibilityLabel("返回")
                    } else {
                        Button {
                            ClaudeHaptics.impact()
                            openSidebar()
                        } label: {
                            ClaudeGlyph.menu.sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.iconInk)
                        }
                        .accessibilityLabel("打开侧栏")
                    }
                }
                if let project {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            store.toggleProjectPin(project.id)
                            ClaudeHaptics.impact()
                        } label: {
                            (project.isPinned ? ClaudeGlyph.pinFilled : .pinOutline).sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.ink)
                        }
                        .accessibilityLabel(project.isPinned ? "取消置顶项目" : "置顶项目")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            ClaudeProjectMenu(store: store, project: project)
                        } label: {
                            ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                                .foregroundStyle(ClaudePalette.ink)
                        }
                        .menuOrder(.fixed)
                        .tint(ClaudePalette.ink)
                        .accessibilityLabel("项目操作")
                    }
                } else if page == .recent {
                    if selecting {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { stopSelecting() }
                                .font(BoardFont.sans(15, weight: .semibold))
                        }
                    } else {
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                Button("选择会话", image: .claudeIconSelectSession) {
                                    selecting = true
                                    ClaudeHaptics.impact()
                                }
                                Divider()
                                Picker("会话", selection: $sessionFilter) {
                                    ForEach(ClaudeSessionFilter.allCases, id: \.self) { filter in
                                        Label(filter.rawValue, image: filter.icon).tag(filter)
                                    }
                                }
                            } label: {
                                ClaudeGlyph.more.sized(ClaudeGlyph.Size.control)
                                    .foregroundStyle(ClaudePalette.moreInk)
                            }
                            .menuOrder(.fixed)
                            .tint(ClaudePalette.ink)
                            .accessibilityLabel("会话操作")
                        }
                    }
                } else if page == .projects {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            ClaudeHaptics.impact()
                            if searching {
                                dismissSearch()
                            } else {
                                withAnimation(reduceMotion ? nil : ClaudeMotion.smooth) {
                                    searching = true
                                }
                            }
                        } label: {
                            ClaudeGlyph.search.sized(17)
                                .foregroundStyle(searching ? BoardTheme.accent : ClaudePalette.iconInk)
                        }
                        .accessibilityLabel(searching ? "关闭搜索" : "搜索项目")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Menu {
                            Picker("项目", selection: $showArchivedProjects) {
                                Label("您的项目", image: "ClaudeIconUser").tag(false)
                                Label("已归档", image: "ClaudeIconArchive").tag(true)
                            }
                        } label: {
                            ClaudeGlyph.filter.sized(17)
                                .foregroundStyle(showArchivedProjects ? BoardTheme.accent : ClaudePalette.iconInk)
                        }
                        .menuOrder(.fixed)
                        .tint(ClaudePalette.ink)
                        .accessibilityLabel("筛选项目")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !(page == .projects && searching) {
                    footer
                        .padding(.horizontal, 23)
                        .padding(.top, 6)
                        .padding(.bottom, (searching ? 7 : 10) + bottomBarHeight)
                }
            }
            .task(id: page) {
                if page == .recent || page.projectID != nil {
                    await store.refreshSessions(silent: true)
                }
            }
            .onChange(of: searching) { _, active in
                isProjectSearching = (page == .projects && active)
            }
            .onChange(of: page) { _, newPage in
                if newPage != .projects {
                    searching = false
                    query = ""
                    isProjectSearching = false
                }
            }
            .onChange(of: showArchivedProjects) { _, _ in
                if searching { dismissSearch() }
            }
            .onChange(of: selecting) { _, selecting in
                if selecting && page == .recent { dismissSearch() }
            }
            .onChange(of: store.isSidebarOpen) { _, open in
                if open { dismissSearch() }
            }
            .onDisappear {
                isProjectSearching = false
            }
            .sheet(item: $activeProjectSheet) { kind in
                if let project {
                    switch kind {
                    case .files:
                        ClaudeProjectFilesSheet(store: store, projectID: project.id)
                    case .instructions:
                        ClaudeProjectInstructionsSheet(store: store, projectID: project.id)
                    case .memory:
                        ClaudeProjectMemorySheet(store: store, projectID: project.id) { session in
                            activeProjectSheet = nil
                            navigate { store.selectSession(session, returningTo: page) }
                        }
                    }
                }
            }
    }

    private func projectActionsBar(for project: ClaudeChatProject) -> some View {
        let filesCount = project.resolvedFiles.count
        let hasInstructions = !(project.instructions?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let memoryCount = project.resolvedMemories.count
        return HStack(spacing: 8) {
            projectActionButton(
                title: filesCount > 0 ? "文件 (\(filesCount))" : "添加文件",
                active: filesCount > 0,
                accent: project.accentColor
            ) {
                activeProjectSheet = .files
            }
            projectActionButton(
                title: hasInstructions ? "已设指令" : "添加指令",
                active: hasInstructions,
                accent: project.accentColor
            ) {
                activeProjectSheet = .instructions
            }
            projectActionButton(
                title: memoryCount > 0 ? "记忆 (\(memoryCount))" : "查看记忆",
                active: memoryCount > 0,
                accent: project.accentColor
            ) {
                activeProjectSheet = .memory
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private func projectActionButton(
        title: String,
        active: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            Text(title)
                .font(BoardFont.sans(14.5, weight: .medium))
                .foregroundStyle(active ? accent : ClaudePalette.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, minHeight: 46)
                .background(
                    Capsule()
                        .fill(active ? accent.opacity(0.08) : ClaudePalette.surface.opacity(0.75))
                )
                .overlay {
                    Capsule().strokeBorder(
                        active ? accent.opacity(0.35) : ClaudePalette.border,
                        lineWidth: 1
                    )
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case .projects:
            let projects = store.projects.filter { $0.isArchived == showArchivedProjects && matches($0.title) }
            let pinnedProjects = showArchivedProjects ? [] : projects.filter(\.isPinned)
            let otherProjects = showArchivedProjects ? projects : projects.filter { !$0.isPinned }
            if projects.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(showArchivedProjects ? "已归档项目" : "项目")
                            .font(BoardFont.sans(28, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 24)
                            .padding(.top, 6)
                            .padding(.bottom, 16)
                        if store.isRestoringCache {
                            if store.showsSessionSkeleton {
                                ClaudeListSkeleton().padding(.horizontal, 28)
                            }
                        } else {
                            emptyState(icon: .projects, title: emptyTitle(showArchivedProjects ? "暂无已归档的项目" : "暂无项目"))
                                .frame(maxWidth: .infinity)
                                .padding(.top, 80)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.refreshForPullToRefresh()
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text(showArchivedProjects ? "已归档项目" : "项目")
                            .font(BoardFont.sans(28, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .padding(.horizontal, 24)
                            .padding(.top, 6)
                            .padding(.bottom, 16)

                        if !pinnedProjects.isEmpty {
                            Text("已置顶")
                                .font(BoardFont.sans(13.5))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .padding(.horizontal, 24)
                                .padding(.bottom, 6)
                            ForEach(pinnedProjects) { project in
                                projectListRow(project)
                            }
                            .padding(.horizontal, 12)
                        }

                        if !otherProjects.isEmpty {
                            if !pinnedProjects.isEmpty {
                                Text("全部")
                                    .font(BoardFont.sans(13.5))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .padding(.horizontal, 24)
                                    .padding(.top, 18)
                                    .padding(.bottom, 6)
                            }
                            ForEach(otherProjects) { project in
                                projectListRow(project)
                            }
                            .padding(.horizontal, 12)
                        }
                    }
                    .padding(.bottom, 16)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .scrollDismissesKeyboard(.interactively)
                .refreshable {
                    await store.refreshForPullToRefresh()
                }
            }
        case .recent, .project:
            if sessions.isEmpty && store.waitingForInitialSessions && searchQuery.isEmpty {
                if store.showsSessionSkeleton {
                    ClaudeListSkeleton().padding(.horizontal, 28)
                        .frame(maxHeight: .infinity, alignment: .top)
                } else {
                    Color.clear
                }
            } else if sessions.isEmpty && searchQuery.isEmpty, let error = store.sessionListError {
                ClaudeEmptyStateView(
                    icon: .wifi,
                    iconTint: BoardTheme.accent,
                    title: "暂时无法载入会话",
                    message: T3ClientError.sanitizeText(error),
                    style: .plain,
                    primaryTitle: "重试",
                    primaryAction: { Task { await store.refreshSessions(silent: true) } }
                )
                .padding(.horizontal, 20)
            } else if sessions.isEmpty {
                if page.projectID != nil {
                    emptyState(icon: .chat, title: "开始新的项目对话", subtitle: "此项目中的会话将显示在这里。")
                } else {
                    emptyState(icon: .chat, title: emptyTitle(sessionFilter == .all ? "暂无会话" : "暂无\(sessionFilter.rawValue)的会话"))
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sessions) { session in
                            Button {
                                if selecting {
                                    if selectedSessions.contains(session.id) { selectedSessions.remove(session.id) }
                                    else { selectedSessions.insert(session.id) }
                                    ClaudeHaptics.impact()
                                } else {
                                    navigate { store.selectSession(session, returningTo: page) }
                                }
                            } label: {
                                row(icon: page == .recent ? nil : .chat,
                                    title: store.displayTitle(for: session),
                                    subtitle: relativeDate(session.updatedAt),
                                    selected: selecting ? selectedSessions.contains(session.id) : nil)
                                    .background(ClaudePalette.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .contextMenu {
                                if !selecting {
                                    ClaudeSessionMenu(store: store, session: session)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .scrollEdgeEffectStyle(.soft, for: .top)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await store.refreshForPullToRefresh() }
            }
        default:
            EmptyView()
        }
    }

    private func projectListRow(_ project: ClaudeChatProject) -> some View {
        Button {
            navigate { store.mode = .project(project.id, fromList: true) }
        } label: {
            HStack(spacing: 14) {
                ClaudeGlyph.projects.sized(17)
                    .foregroundStyle(project.accentColor)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text(BoardFont.isolatingFallbacks(project.title))
                    .font(BoardFont.sans(16))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Spacer(minLength: 12)
                Text(relativeDate(project.updatedAt))
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .monospacedDigit()
            }
            .padding(.horizontal, 12)
            .frame(height: 54)
            .background(ClaudePalette.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contextMenu {
            ClaudeProjectMenu(store: store, project: project, showsPin: true)
        }
    }

    private func row(icon: ClaudeGlyph?, title: String, subtitle: String, projectIcon: Bool = false, selected: Bool? = nil) -> some View {
        let showsLeading = selected != nil || icon != nil
        return HStack(alignment: .center, spacing: 14) {
            if showsLeading {
                Group {
                    if let selected {
                        (selected ? ClaudeGlyph.selectedCircle : .circle).sized(ClaudeGlyph.Size.emphasis)
                    } else if let icon {
                        icon.sized(projectIcon ? ClaudeGlyph.Size.inline : 18)
                    }
                }
                .foregroundStyle(selected == true ? BoardTheme.accent : ClaudePalette.mutedInk)
                .frame(width: 24, height: 24)
                .background(projectIcon ? ClaudePalette.composerPlusFill : .clear, in: .rect(cornerRadius: 7))
                .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(BoardFont.isolatingFallbacks(title))
                    .font(BoardFont.sans(16, weight: icon == nil ? .medium : .regular))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Text(subtitle)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, icon == nil ? 11 : 12)
        .frame(minHeight: icon == nil ? 62 : 70, alignment: icon == nil ? .center : .top)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected == true ? .isSelected : [])
    }

    @ViewBuilder private var footer: some View {
        if selecting {
            HStack {
                Button("全选") { selectedSessions = Set(sessions.map(\.id)) }
                Spacer()
                Button(sessionFilter == .archived ? "取消归档" : "归档") {
                    store.setArchived(sessionFilter != .archived, sessionIDs: selectedSessions)
                    ClaudeHaptics.impact()
                    stopSelecting()
                }
                .disabled(selectedSessions.isEmpty)
            }
            .font(BoardFont.sans(15))
            .frame(height: 44)
        } else if page == .projects && !searching {
            HStack {
                Spacer(minLength: 0)
                ClaudeNewButton(title: "新建项目", height: 44) {
                    ClaudeHaptics.impact()
                    store.projectEditor = ClaudeProjectEditorRequest(project: nil)
                }
            }
            .frame(height: 44)
        } else if page.projectID == nil {
            ClaudeExpandableSearchActions(
                title: page == .projects ? "新建项目" : "新建会话",
                query: searchText,
                searching: $searching,
                focused: $searchFocused,
                onDismiss: dismissSearch
            ) {
                if page == .projects {
                    ClaudeHaptics.impact()
                    store.projectEditor = ClaudeProjectEditorRequest(project: nil)
                } else {
                    navigate { store.startNewChat(returningTo: page) }
                }
            }
        } else {
            HStack {
                Spacer(minLength: 0)
                ClaudeNewButton(title: "新建会话") {
                    navigate { store.startNewChat(returningTo: page, inProject: page.projectID) }
                }
            }
            .frame(height: 44)
        }
    }

    private func emptyState(icon: ClaudeGlyph, title: String, subtitle: String? = nil) -> some View {
        ClaudeEmptyStateView(
            icon: icon,
            title: title,
            message: subtitle,
            style: .plain
        )
        .padding(.horizontal, 12)
    }

    private func matches(_ title: String) -> Bool {
        let query = searchQuery
        return query.isEmpty || title.localizedCaseInsensitiveContains(query)
    }

    private func emptyTitle(_ title: String) -> String {
        searchQuery.isEmpty ? title : "未找到匹配的结果"
    }

    private func relativeDate(_ date: Date) -> String {
        date.formatted(.relative(presentation: .numeric, unitsStyle: .wide).locale(Locale(identifier: "zh_CN")))
    }

    private func dismissSearch() {
        searchFocused = false
        withAnimation(reduceMotion ? nil : ClaudeMotion.smooth) {
            searching = false
            query = ""
        }
    }

    private func stopSelecting() {
        selecting = false
        selectedSessions = []
    }

    private func navigate(_ action: @escaping () -> Void) {
        searchFocused = false
        ClaudeHaptics.impact()
        push(action)
    }
}

enum ClaudeSessionFilter: String, CaseIterable {
    case all = "全部", pinned = "已置顶", archived = "已归档"

    var icon: String {
        switch self {
        case .all: "ClaudeIconChats"
        case .pinned: "ClaudeIconMenuPin"
        case .archived: "ClaudeIconArchive"
        }
    }
}

struct ClaudeExpandableSearchActions: View {
    let title: String
    var prompt = "搜索"
    @Binding var query: String
    @Binding var searching: Bool
    @FocusState.Binding var focused: Bool
    let onDismiss: () -> Void
    let onCreate: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.boardBottomBarHeight) private var bottomBarHeight

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                Button {
                    ClaudeHaptics.impact()
                    withAnimation(reduceMotion ? nil : ClaudeMotion.smooth) { searching = true }
                    focused = true
                } label: {
                    ClaudeGlyph.search.sized(searching ? 12 : 15)
                        .foregroundStyle(searching ? ClaudePalette.secondaryInk : ClaudePalette.iconInk)
                        .frame(width: searching ? 39 : 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("搜索")
                if searching {
                    TextField(prompt, text: $query)
                        .font(BoardFont.sans(16))
                        .focused($focused)
                        .submitLabel(.search)
                        .onSubmit { focused = false }
                        .onAppear { focused = true }
                        .accessibilityIdentifier("claude-expandable-search-field")
                        .transition(.opacity)
                }
            }
            .frame(width: searching ? max(44, geometry.size.width - 52) : 44, height: 44, alignment: .leading)
            .clipShape(Capsule())
            .glassEffect(.regular.interactive(), in: .capsule)
            .frame(width: geometry.size.width, height: 44, alignment: .leading)
            .overlay(alignment: .trailing) {
                ClaudeBrowseSearchAction(title: title, searching: searching) {
                    if searching { onDismiss() } else { onCreate() }
                }
            }
        }
        .frame(height: 44)
    }
}

private struct ClaudeBrowseSearchAction: View {
    let title: String
    let searching: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                HStack(spacing: 10.5) {
                    ClaudePlusIcon(color: ClaudePalette.canvas, size: ClaudeGlyph.Size.text)
                    Text(title).font(BoardFont.sans(15, weight: .medium))
                }
                .foregroundStyle(ClaudePalette.canvas)
                .padding(.horizontal, 14)
                .fixedSize()
                .opacity(searching ? 0 : 1)

                ClaudeGlyph.close.sized(15)
                    .foregroundStyle(ClaudePalette.iconInk)
                    .opacity(searching ? 1 : 0)
            }
            .frame(width: searching ? 44 : 112.5, height: searching ? 44 : 42)
            .clipShape(Capsule())
            .glassEffect(.regular.tint(searching ? .clear : ClaudePalette.ink).interactive(), in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(searching ? "关闭搜索" : title)
    }
}

struct ClaudeProjectMenu: View {
    let store: ClaudeChatStore
    let project: ClaudeChatProject
    var showsPin = false

    private var pinTitle: String { project.isPinned ? "取消置顶" : "置顶" }
    private var pinIcon: String { project.isPinned ? "ClaudeIconPinSlash" : "ClaudeIconPin" }
    private var archiveTitle: String { project.isArchived ? "取消归档" : "归档" }

    var contextMenu: UIMenu {
        var groups: [UIMenuElement] = []
        if showsPin {
            let pin = UIAction(title: pinTitle, image: ClaudeGlyph.menuImage(project.isPinned ? "PinSlash" : "Pin")) { _ in togglePin() }
            groups.append(UIMenu(options: .displayInline, children: [pin]))
        }
        let edit = UIAction(title: "编辑详情", image: ClaudeGlyph.menuImage("Note")) { _ in editProject() }
        let archive = UIAction(title: archiveTitle, image: ClaudeGlyph.menuImage("Archive")) { _ in toggleArchive() }
        let delete = UIAction(title: "删除", image: ClaudeGlyph.menuImage("Trash"),
                              attributes: .destructive) { _ in confirmDeletion() }
        groups.append(UIMenu(options: .displayInline, children: [edit]))
        groups.append(UIMenu(options: .displayInline, children: [archive, delete]))
        return UIMenu(children: groups)
    }

    var body: some View {
        if showsPin {
            Button(action: togglePin) {
                Label(pinTitle, image: pinIcon)
            }
            Divider()
        }

        Button(action: editProject) {
            Label("编辑详情", image: "ClaudeIconNote")
        }

        Divider()

        Button(action: toggleArchive) {
            Label(archiveTitle, image: "ClaudeIconArchive")
        }

        Button(role: .destructive, action: confirmDeletion) {
            Label("删除", image: "ClaudeIconTrash")
        }
    }

    private func togglePin() {
        store.toggleProjectPin(project.id)
    }

    private func editProject() {
        store.projectEditor = ClaudeProjectEditorRequest(project: project)
    }

    private func toggleArchive() {
        store.toggleProjectArchive(project.id)
        if store.mode.projectID == project.id {
            withAnimation(ClaudeMotion.smooth) {
                store.mode = .projects
            }
        }
    }

    private func confirmDeletion() {
        store.projectToDelete = project
    }
}

struct ClaudeProjectEditorSheet: View {
    let store: ClaudeChatStore
    let request: ClaudeProjectEditorRequest
    var onCreated: (ClaudeChatProject) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var details: String
    @State private var selectedColorKey: String

    init(
        store: ClaudeChatStore,
        request: ClaudeProjectEditorRequest,
        onCreated: @escaping (ClaudeChatProject) -> Void = { _ in }
    ) {
        self.store = store
        self.request = request
        self.onCreated = onCreated
        _title = State(initialValue: request.project?.title ?? "")
        _details = State(initialValue: request.project?.description ?? "")
        _selectedColorKey = State(initialValue: request.project?.projectColor.rawValue ?? ClaudeProjectColor.terracotta.rawValue)
    }

    private var canSave: Bool {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = details.trimmingCharacters(in: .whitespacesAndNewlines)
        let colorChanged = request.project.map { $0.projectColor.rawValue != selectedColorKey } ?? false
        return !name.isEmpty && (
            name != request.project?.title ||
            description != (request.project?.description ?? "") ||
            colorChanged
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("您在做什么项目？")
                        TextField("项目名称", text: $title)
                            .font(BoardFont.sans(14))
                            .tint(ClaudePalette.ink)
                            .accessibilityLabel("项目名称")
                            .padding(.horizontal, 15)
                            .frame(height: 46)
                            .background(ClaudePalette.surface, in: Capsule())
                            .overlay { Capsule().strokeBorder(ClaudePalette.ink.opacity(0.14), lineWidth: 0.5) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("项目颜色")
                        HStack(spacing: 0) {
                            ForEach(ClaudeProjectColor.allCases) { option in
                                let selected = selectedColorKey == option.rawValue
                                Button {
                                    ClaudeHaptics.impact()
                                    selectedColorKey = option.rawValue
                                } label: {
                                    ZStack {
                                        Circle()
                                            .fill(option.color)
                                            .frame(width: 28, height: 28)
                                        if selected {
                                            Circle()
                                                .strokeBorder(option.color, lineWidth: 2)
                                                .frame(width: 36, height: 36)
                                            ClaudeGlyph.check.sized(11)
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(option.label)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay { RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(ClaudePalette.ink.opacity(0.14), lineWidth: 0.5) }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        fieldLabel("您想实现什么目标？")
                        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
                        TextEditor(text: $details)
                            .font(BoardFont.sans(14))
                            .tint(ClaudePalette.ink)
                            .scrollContentBackground(.hidden)
                            .accessibilityLabel("项目目标")
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .frame(height: 128)
                            .background(ClaudePalette.surface, in: shape)
                            .overlay { shape.strokeBorder(ClaudePalette.ink.opacity(0.14), lineWidth: 0.5) }
                            .overlay(alignment: .topLeading) {
                                if details.isEmpty {
                                    Text("描述您的项目、目标、主题等…")
                                        .font(BoardFont.sans(14))
                                        .foregroundStyle(ClaudePalette.placeholderInk)
                                        .padding(.leading, 15)
                                        .padding(.top, 12)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                }
                .padding(.horizontal, 15)
                .padding(.top, 12)
                .padding(.bottom, 14)
            }
            .scrollDismissesKeyboard(.interactively)
            .foregroundStyle(ClaudePalette.ink)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader(request.project == nil ? "新建项目" : "编辑详情", leadingLabel: "关闭编辑") {
                AppHeaderSaveButton(label: "保存项目", canSave: canSave) {
                    if let project = store.saveProject(
                        title: title,
                        description: details,
                        colorKey: selectedColorKey,
                        id: request.project?.id
                    ) {
                        let isNew = request.project == nil
                        dismiss()
                        if isNew { onCreated(project) }
                    }
                }
            }
        }
        .presentationBackground(ClaudePalette.canvas)
    }

    private func fieldLabel(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(14, weight: .semibold))
            .foregroundStyle(ClaudePalette.placeholderInk)
            .padding(.leading, 16)
    }
}

private struct ClaudeProjectInstructionsSheet: View {
    let store: ClaudeChatStore
    let projectID: String
    @Environment(\.dismiss) private var dismiss
    @State private var instructionsText: String
    @State private var initialInstructions: String

    init(store: ClaudeChatStore, projectID: String) {
        self.store = store
        self.projectID = projectID
        let current = store.projects.first(where: { $0.id == projectID })?.instructions ?? ""
        _instructionsText = State(initialValue: current)
        _initialInstructions = State(initialValue: current)
    }

    private var canSave: Bool {
        instructionsText.trimmingCharacters(in: .whitespacesAndNewlines) !=
            initialInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("设置该项目的专属回复规范、技术栈约束或背景要求，在此项目内发起的对话都会自动携带。")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineSpacing(3)
                        .padding(.horizontal, 6)

                    let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
                    TextEditor(text: $instructionsText)
                        .font(BoardFont.sans(15))
                        .tint(ClaudePalette.ink)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("项目指令")
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 220)
                        .background(ClaudePalette.surface, in: shape)
                        .overlay { shape.strokeBorder(ClaudePalette.border, lineWidth: 0.5) }
                        .overlay(alignment: .topLeading) {
                            if instructionsText.isEmpty {
                                Text("例如：所有代码示例使用 Swift 6 并发，回复直接给结论…")
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.placeholderInk)
                                    .padding(.horizontal, 17)
                                    .padding(.vertical, 16)
                                    .allowsHitTesting(false)
                                    .accessibilityHidden(true)
                            }
                        }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader("项目指令", leadingLabel: "关闭项目指令") {
                AppHeaderSaveButton(label: "保存项目指令", canSave: canSave) {
                    store.updateProjectInstructions(projectID, instructions: instructionsText)
                    dismiss()
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ClaudePalette.canvas)
    }
}

private struct ClaudeProjectFilesSheet: View {
    let store: ClaudeChatStore
    let projectID: String
    @Environment(\.dismiss) private var dismiss
    @State private var showingImporter = false
    @State private var expandedFileID: String?
    @State private var importError: String?

    private var files: [ClaudeProjectFile] {
        store.projects.first(where: { $0.id == projectID })?.resolvedFiles ?? []
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("导入纯文本、Markdown、JSON 或代码文件作为项目参考资料，在项目内提问时自动带入。")
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineSpacing(3)
                        .padding(.horizontal, 4)

                    Button {
                        ClaudeHaptics.impact()
                        showingImporter = true
                    } label: {
                        HStack(spacing: 8) {
                            ClaudePlusIcon(color: ClaudePalette.ink, size: ClaudeGlyph.Size.text)
                            Text("从设备导入文本或代码文件")
                                .font(BoardFont.sans(15.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                        }
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .claudeCard()
                    }
                    .buttonStyle(.plain)

                    if files.isEmpty {
                        Text("暂未添加任何文件")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.placeholderInk)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 36)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(files.enumerated()), id: \.element.id) { index, file in
                                let expanded = expandedFileID == file.id
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 12) {
                                        Button {
                                            withAnimation(ClaudeMotion.snappy) {
                                                expandedFileID = expanded ? nil : file.id
                                            }
                                        } label: {
                                            HStack(spacing: 10) {
                                                ClaudeGlyph.file.sized(17)
                                                    .foregroundStyle(ClaudePalette.mutedInk)
                                                VStack(alignment: .leading, spacing: 2) {
                                                    Text(file.name)
                                                        .font(BoardFont.sans(15.5, weight: .medium))
                                                        .foregroundStyle(ClaudePalette.ink)
                                                        .lineLimit(1)
                                                    Text("\(file.content.count) 字符")
                                                        .font(BoardFont.sans(12))
                                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                                }
                                                Spacer()
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)

                                        Button {
                                            ClaudeHaptics.impact()
                                            store.removeProjectFile(projectID, fileID: file.id)
                                        } label: {
                                            ClaudeGlyph.trash.sized(15)
                                                .foregroundStyle(ClaudePalette.destructive)
                                                .frame(width: 36, height: 36)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("移除 \(file.name)")
                                    }
                                    if expanded {
                                        Text(String(file.content.prefix(1600)))
                                            .font(.system(size: 12.5, design: .monospaced))
                                            .foregroundStyle(ClaudePalette.secondaryInk)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(12)
                                            .background(ClaudePalette.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                                    }
                                }
                                .padding(.horizontal, 18)
                                .padding(.vertical, 12)

                                if index + 1 < files.count {
                                    ClaudeDivider(leading: 18, trailing: 18)
                                }
                            }
                        }
                        .claudeCard()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader("项目文件", leadingLabel: "关闭项目文件") { EmptyView() }
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.plainText, .sourceCode, .json, .xml, .commaSeparatedText, .html],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let granted = url.startAccessingSecurityScopedResource()
                    defer { if granted { url.stopAccessingSecurityScopedResource() } }
                    do {
                        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                        guard values.isRegularFile == true else {
                            importError = "请选择普通文本或代码文件。"
                            return
                        }
                        if let fileSize = values.fileSize, fileSize > 512 * 1024 {
                            importError = "文件超过 512 KB 上限，请选用更精简的文本文件。"
                            return
                        }
                        let data = try Data(contentsOf: url)
                        guard data.count <= 512 * 1024 else {
                            importError = "文件超过 512 KB 上限，请选用更精简的文本文件。"
                            return
                        }
                        guard let text = String(data: data, encoding: .utf8) else {
                            importError = "仅支持 UTF-8 编码的纯文本或代码文件。"
                            return
                        }
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else {
                            importError = "所选文件内容为空。"
                            return
                        }
                        store.addProjectFile(projectID, name: url.lastPathComponent, content: String(trimmed.prefix(64_000)))
                    } catch {
                        importError = "读取文件失败：\(error.localizedDescription)"
                    }
                case .failure(let error):
                    importError = "无法导入文件：\(error.localizedDescription)"
                }
            }
            .alert("导入文件", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("好", role: .cancel) { importError = nil }
            } message: {
                Text(importError ?? "")
            }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ClaudePalette.canvas)
    }
}

private struct ClaudeProjectMemorySheet: View {
    let store: ClaudeChatStore
    let projectID: String
    let onSelectSession: (ClaudeChatSession) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draftMemory = ""

    private var project: ClaudeChatProject? {
        store.projects.first(where: { $0.id == projectID })
    }

    private var projectSessions: [ClaudeChatSession] {
        store.sessions.filter { store.projectID(for: $0) == projectID && !store.isArchived($0) }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let project {
                        ClaudeSectionHeader(title: "长期背景记忆", leading: 4, top: 4, bottom: 8)
                        VStack(spacing: 0) {
                            HStack(spacing: 10) {
                                TextField("添加一条本项目要记住的事实或偏好…", text: $draftMemory)
                                    .font(BoardFont.sans(15))
                                    .foregroundStyle(ClaudePalette.ink)
                                Button("添加") {
                                    let trimmed = draftMemory.trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !trimmed.isEmpty else { return }
                                    ClaudeHaptics.impact()
                                    store.addProjectMemory(projectID, text: trimmed)
                                    draftMemory = ""
                                }
                                .font(BoardFont.sans(14.5, weight: .semibold))
                                .foregroundStyle(draftMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ClaudePalette.placeholderInk : project.accentColor)
                                .disabled(draftMemory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                            .padding(.horizontal, 18)
                            .frame(minHeight: 50)

                            let memories = project.resolvedMemories
                            if !memories.isEmpty {
                                ForEach(Array(memories.enumerated()), id: \.offset) { index, item in
                                    ClaudeDivider(leading: 18, trailing: 18)
                                    HStack(spacing: 12) {
                                        Text(item)
                                            .font(BoardFont.sans(14.5))
                                            .foregroundStyle(ClaudePalette.ink)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Button {
                                            ClaudeHaptics.impact()
                                            store.removeProjectMemory(projectID, at: index)
                                        } label: {
                                            ClaudeGlyph.close.sized(11)
                                                .foregroundStyle(ClaudePalette.secondaryInk)
                                                .frame(width: 32, height: 32)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel("删除记忆")
                                    }
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 12)
                                }
                            }
                        }
                        .claudeCard()

                        if let desc = project.description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
                            ClaudeSectionHeader(title: "项目目标", leading: 4, top: 20, bottom: 8)
                            Text(desc)
                                .font(BoardFont.sans(14.5))
                                .foregroundStyle(ClaudePalette.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .claudeCard(padded: true)
                        }

                        if let inst = project.instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !inst.isEmpty {
                            ClaudeSectionHeader(title: "项目指令", leading: 4, top: 20, bottom: 8)
                            Text(inst)
                                .font(BoardFont.sans(14.5))
                                .foregroundStyle(ClaudePalette.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .claudeCard(padded: true)
                        }

                        ClaudeSectionHeader(title: "关联会话（\(projectSessions.count)）", leading: 4, top: 20, bottom: 8)
                        if projectSessions.isEmpty {
                            Text("暂无归属此项目的会话")
                                .font(BoardFont.sans(14))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .claudeCard(padded: true)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(projectSessions.enumerated()), id: \.element.id) { index, session in
                                    Button {
                                        ClaudeHaptics.impact()
                                        onSelectSession(session)
                                    } label: {
                                        HStack(spacing: 12) {
                                            ClaudeGlyph.chat.sized(15)
                                                .foregroundStyle(ClaudePalette.mutedInk)
                                            Text(BoardFont.isolatingFallbacks(store.displayTitle(for: session)))
                                                .font(BoardFont.sans(15.5))
                                                .foregroundStyle(ClaudePalette.ink)
                                                .lineLimit(1)
                                            Spacer()
                                            ClaudeGlyph.chevron.sized(11)
                                                .foregroundStyle(ClaudePalette.placeholderInk)
                                        }
                                        .padding(.horizontal, 18)
                                        .frame(height: 48)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if index + 1 < projectSessions.count {
                                        ClaudeDivider(leading: 18, trailing: 18)
                                    }
                                }
                            }
                            .claudeCard()
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .appTitledHeader("项目记忆", leadingLabel: "关闭项目记忆") { EmptyView() }
        }
        .presentationDetents([.medium, .large])
        .presentationCornerRadius(ClaudeRadius.sheet)
        .presentationDragIndicator(.hidden)
        .presentationBackground(ClaudePalette.canvas)
    }
}

struct ClaudeDelayedSkeleton<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var visible = false

    var body: some View {
        ZStack {
            Color.clear
            if visible { content() }
        }
        .task {
            do {
                try await Task.sleep(for: .milliseconds(350))
                visible = true
            } catch { }
        }
    }
}

struct ClaudeListSkeleton: View {
    var count = 10
    var rowHeight: CGFloat = 70
    var sidebar = false

    var body: some View {
        VStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { _ in
                HStack(alignment: .top, spacing: 11) {
                    Circle().frame(width: sidebar ? 18 : 22, height: sidebar ? 18 : 22)
                    VStack(alignment: .leading, spacing: 8) {
                        Capsule().frame(height: 10)
                        if !sidebar { Capsule().frame(width: 42, height: 7).opacity(0.55) }
                    }
                    .padding(.top, 3)
                    Spacer(minLength: sidebar ? 7 : 35)
                }
                .padding(.top, 12)
                .frame(height: rowHeight, alignment: .top)
            }
        }
        .foregroundStyle(ClaudePalette.placeholderInk.opacity(0.25))
        .modifier(SkeletonShimmer())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入会话列表")
    }
}

struct ClaudeTranscriptSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .frame(width: 226, height: 48)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Capsule().frame(height: 10)
            Capsule().frame(height: 10).padding(.trailing, 56)
            Capsule().frame(width: 186, height: 10)
        }
        .padding(16)
        .foregroundStyle(ClaudePalette.placeholderInk.opacity(0.23))
        .modifier(SkeletonShimmer())
        .frame(maxHeight: .infinity, alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在载入对话")
    }
}

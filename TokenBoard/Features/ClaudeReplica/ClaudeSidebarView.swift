import SwiftUI
import UIKit

/// 左侧推拉抽屉（#F3F3F0 底）：Claude Serif 标题 + 右上圆形搜索 + 已置顶 / 最近会话 / 查看全部，
/// 底部左侧头像（进设置）与居中黑色「+ 新建对话」药丸（主导航已迁至底部 4 图标 Dock）。
struct ClaudeSidebarView: View {
    @Bindable var store: ClaudeChatStore
    var onNavigate: (@escaping () -> Void) -> Void

    @State private var isSearching = false
    @State private var searchQuery = ""
    @State private var pendingSearchSession: ClaudeChatSession?
    @State private var pendingSearchProject: String?
    @Namespace private var searchTransition

    private let rowHeight: CGFloat = 48
    private let searchSource = "sidebar-search"
    private let sessionShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    private let historyInsets = EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)

    private var normalizedSearchQuery: String {
        searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredSessions: [ClaudeChatSession] {
        let query = normalizedSearchQuery
        let active = store.sessions.filter { !store.isArchived($0) }
        if query.isEmpty {
            let activeID = store.mode == .chat ? store.activeSessionId : nil
            return Array(active.lazy.filter { $0.id != activeID }.prefix(4))
        }
        return active.filter { store.displayTitle(for: $0).localizedCaseInsensitiveContains(query) }
    }

    private var visibleSessions: [ClaudeChatSession] {
        Array(store.sessions.lazy.filter { !store.isPinned($0) && !store.isArchived($0) }.prefix(8))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerRow
                .frame(height: 48)
                .padding(.leading, 16)
                .padding(.trailing, 16)
                .padding(.top, -2)
                .padding(.bottom, 6)

            historyList

            Spacer(minLength: 0)

            bottomBar
                .padding(.horizontal, 16)
                .padding(.bottom, 4)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .claudeZoomSearch(isPresented: $isSearching, id: searchSource, namespace: searchTransition, onDismiss: finishSearch) {
            searchSheet
        }
    }

    private var headerRow: some View {
        HStack {
            Text("TokenBoard")
                .font(BoardFont.font(26, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
                .accessibilityLabel("TokenBoard")

            Spacer()
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(BoardFont.sans(13.5))
            .foregroundStyle(ClaudePalette.secondaryInk)
            .padding(.leading, 24)
            .padding(.top, 15)
            .padding(.bottom, 9)
    }

    private var searchSheet: some View {
        let query = normalizedSearchQuery
        let sessions = filteredSessions
        let projects = store.projects.filter { !$0.isArchived && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }

        return ClaudeZoomSearchContent(query: $searchQuery, placeholder: "搜索会话和项目") {
            VStack(alignment: .leading, spacing: 0) {
                if !sessions.isEmpty {
                    ClaudeZoomSearchSection(title: query.isEmpty ? "最近使用" : "搜索结果")
                    ClaudeZoomSearchGroup {
                        ForEach(sessions) { session in
                            Button {
                                ClaudeHaptics.impact()
                                pendingSearchSession = session
                                isSearching = false
                            } label: {
                                ClaudeSettingsRowContent(icon: ClaudeGlyph.chat.image, title: store.displayTitle(for: session)) {}
                                    .lineLimit(1)
                            }
                            .buttonStyle(ClaudeSettingsRowButtonStyle())
                        }
                    }
                }

                if !projects.isEmpty {
                    ClaudeZoomSearchSection(title: "项目")
                    ClaudeZoomSearchGroup {
                        ForEach(projects) { project in
                            Button {
                                ClaudeHaptics.impact()
                                pendingSearchProject = project.id
                                isSearching = false
                            } label: {
                                ClaudeSettingsRowContent(
                                    icon: ClaudeGlyph.projects.image, title: project.title, iconTint: project.accentColor
                                ) {}
                                .lineLimit(1)
                            }
                            .buttonStyle(ClaudeSettingsRowButtonStyle())
                        }
                    }
                } else if sessions.isEmpty {
                    Text("未找到匹配的会话")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .padding(.horizontal, ClaudeSettingsLayout.margin)
                        .padding(.top, 15)
                }
            }
        }
    }


    private func finishSearch() {
        searchQuery = ""
        if let session = pendingSearchSession {
            pendingSearchSession = nil
            onNavigate { store.selectSession(session) }
        } else if let project = pendingSearchProject {
            pendingSearchProject = nil
            onNavigate { store.mode = .project(project) }
        }
    }

    private var codeNavRow: some View {
        navRow(
            icon: .code,
            title: "Code",
            selected: store.mode == .code
        ) {
            openPage(.code)
        }
    }

    private func navRow(
        icon: ClaudeGlyph,
        title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            navRowLabel(icon: icon, title: title)
                .background(selected ? ClaudePalette.sidebarSelected : ClaudePalette.sidebar, in: sessionShape)
        }
        .buttonStyle(.plain)
    }

    private func navRowLabel(icon: ClaudeGlyph, title: String, iconColor: Color = ClaudePalette.ink) -> some View {
        HStack(spacing: 12) {
            icon.sized(ClaudeGlyph.Size.emphasis)
                .accessibilityHidden(true)
                .foregroundStyle(iconColor)
                .frame(width: 22)
            Text(title)
                .font(BoardFont.sans(16))
                .foregroundStyle(ClaudePalette.ink)
            Spacer()
        }
        .padding(.horizontal, 10)
        .frame(height: rowHeight)
        .contentShape(Rectangle())
    }

    private var historyList: some View {
        let pinnedSessions = store.sessions.filter { store.isPinned($0) && !store.isArchived($0) }
        let pinnedProjects = store.projects.filter { $0.isPinned && !$0.isArchived }
        return List {
            if !pinnedProjects.isEmpty || !pinnedSessions.isEmpty {
                sectionLabel("已置顶")
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                ForEach(pinnedProjects) { project in
                    Button {
                        openPage(.project(project.id))
                    } label: {
                        navRowLabel(icon: .projects, title: project.title, iconColor: project.accentColor)
                            .background(
                                store.mode.projectID == project.id ? ClaudePalette.sidebarSelected : ClaudePalette.sidebar,
                                in: sessionShape
                            )
                    }
                    .buttonStyle(.plain)
                    .clipShape(sessionShape)
                    .contentShape(.contextMenuPreview, sessionShape)
                    .contextMenu {
                        ClaudeProjectMenu(store: store, project: project, showsPin: true)
                    }
                    .listRowInsets(historyInsets)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
                ForEach(pinnedSessions, content: historyRow)
            }

            sectionLabel("最近")
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            if visibleSessions.isEmpty && store.showsSessionSkeleton {
                ClaudeListSkeleton(count: 3, rowHeight: rowHeight, sidebar: true)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else if visibleSessions.isEmpty && !store.waitingForInitialSessions {
                Text("暂无最近会话")
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.leading, 26)
                    .padding(.top, 12)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(visibleSessions, content: historyRow)
            }
            Button {
                openPage(.recent)
            } label: {
                HStack(spacing: 6) {
                    Text("查看全部")
                        .font(BoardFont.sans(15))
                    ClaudeGlyph.chevron.sized(ClaudeGlyph.Size.inline)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(ClaudePalette.mutedInk)
                .padding(.leading, 16)
                .frame(height: rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 0, leading: 10, bottom: 0, trailing: 10))
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .environment(\.defaultMinListRowHeight, 0)
    }

    private func historyRow(_ session: ClaudeChatSession) -> some View {
        sessionRow(session)
            .clipShape(sessionShape)
            .contentShape(.contextMenuPreview, sessionShape)
            .contextMenu {
                ClaudeSessionMenu(store: store, session: session, showsArchive: false)
            } preview: {
                ClaudeSessionPreview(store: store, session: session)
            }
            .listRowInsets(historyInsets)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }

    private func sessionRow(_ session: ClaudeChatSession) -> some View {
        Button {
            choose { store.selectSession(session) }
        } label: {
            sessionLabel(icon: .chat, title: store.displayTitle(for: session), height: rowHeight, inset: 10)
                .background(
                    store.activeSessionId == session.id && store.mode == .chat
                        ? ClaudePalette.sidebarSelected : ClaudePalette.sidebar,
                    in: sessionShape
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sessionLabel(
        icon: ClaudeGlyph,
        title: String,
        height: CGFloat,
        inset: CGFloat = 16,
        iconColor: Color = ClaudePalette.mutedInk
    ) -> some View {
        HStack(spacing: 12) {
            icon.sized(ClaudeGlyph.Size.emphasis)
                .accessibilityHidden(true)
                .foregroundStyle(iconColor)
                .frame(width: 22)
            Text(BoardFont.isolatingFallbacks(title))
                .font(BoardFont.sans(16))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, inset)
        .frame(height: height)
    }

    private var bottomBar: some View {
        HStack(spacing: 10) {
            ClaudeCircleIconButton(accessibilityLabel: "打开设置", size: 44) {
                ClaudeHaptics.impact()
                store.isSettingsPresented = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(ClaudePalette.iconInk)
            }

            Button {
                ClaudeHaptics.impact()
                isSearching = true
            } label: {
                HStack(spacing: 8) {
                    Text("搜索")
                        .font(BoardFont.sans(16))
                        .foregroundStyle(ClaudePalette.placeholderInk)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .glassEffect(.regular.interactive(), in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(ClaudePressButtonStyle(scale: 0.98))
            .accessibilityLabel("搜索会话")
            .claudeZoomSearchSource(id: searchSource, namespace: searchTransition, color: ClaudePalette.sidebar)

            Button {
                choose { store.startNewChat(incognito: false) }
            } label: {
                ClaudeGlyph.compose.sized(18)
                    .foregroundStyle(ClaudePalette.canvas)
                    .frame(width: 44, height: 44)
                    .background(ClaudePalette.heroDark, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(ClaudePressButtonStyle(scale: 0.94))
            .accessibilityLabel("新建对话")
        }
    }

    private func openPage(_ page: ClaudeReplicaMode) {
        choose { store.mode = page }
    }

    private func choose(_ action: @escaping () -> Void) {
        ClaudeHaptics.impact()
        onNavigate(action)
    }
}

struct ClaudeSessionMenu: View {
    let store: ClaudeChatStore
    let session: ClaudeChatSession?
    var sharesConversation = false
    var showsArchive = true

    var contextMenu: UIMenu {
        guard let session else { return UIMenu(children: []) }
        let pin = UIAction(title: store.isPinned(session) ? "取消置顶" : "置顶",
                           image: ClaudeGlyph.menuImage(store.isPinned(session) ? "PinSlash" : "Pin")) { _ in
            store.togglePin(session)
        }
        var actions: [UIMenuElement] = [
            UIAction(title: "重命名", image: ClaudeGlyph.menuImage("Rename")) { _ in rename(session) }
        ]
        let projects = store.projects.filter { !$0.isArchived }
        if !projects.isEmpty || store.projectID(for: session) != nil {
            var assignments: [UIMenuElement] = projects.map { project in
                UIAction(title: project.title) { _ in store.assign(session, to: project.id) }
            }
            if store.projectID(for: session) != nil {
                assignments.append(UIAction(title: "移出项目") { _ in store.assign(session, to: nil) })
            }
            actions.append(UIMenu(title: "添加到项目", image: ClaudeGlyph.menuImage("Projects"), children: assignments))
        }
        if showsArchive {
            actions.append(UIAction(title: store.isArchived(session) ? "取消归档" : "归档",
                                    image: ClaudeGlyph.menuImage("Archive")) { _ in
                store.setArchived(!store.isArchived(session), sessionIDs: [session.id])
            })
        }
        let delete = UIAction(title: "删除", image: ClaudeGlyph.menuImage("Trash"), attributes: .destructive) { _ in
            store.sessionToDelete = session
        }
        return UIMenu(children: [
            UIMenu(options: .displayInline, children: [pin]),
            UIMenu(options: .displayInline, children: actions),
            UIMenu(options: .displayInline, children: [delete])
        ])
    }

    var body: some View {
        if let session {
            Button {
                store.togglePin(session)
            } label: {
                if store.isPinned(session) {
                    Label("取消置顶", image: "ClaudeIconPinSlash")
                } else {
                    Label("置顶", image: "ClaudeIconPin")
                }
            }
            Divider()
        }

        if sharesConversation {
            ShareLink(
                item: ClaudeChatMarkdownExport(title: shareTitle, messages: store.messages),
                preview: SharePreview(shareTitle)
            ) {
                Label("分享", image: "ClaudeIconShare")
            }
        }

        if let session {
            Button {
                rename(session)
            } label: {
                Label("重命名", image: "ClaudeIconRename")
            }

            let projects = store.projects.filter { !$0.isArchived }
            if !projects.isEmpty || store.projectID(for: session) != nil {
                Menu {
                    ForEach(projects) { project in
                        Button(project.title) { store.assign(session, to: project.id) }
                    }
                    if store.projectID(for: session) != nil {
                        Button("移出项目") { store.assign(session, to: nil) }
                    }
                } label: {
                    Label("添加到项目", image: "ClaudeIconProjects")
                }
            }
            if showsArchive {
                Button {
                    store.setArchived(!store.isArchived(session), sessionIDs: [session.id])
                } label: {
                    Label(store.isArchived(session) ? "取消归档" : "归档", image: "ClaudeIconArchive")
                }
            }

            Divider()

            Button(role: .destructive) {
                store.sessionToDelete = session
            } label: {
                Label("删除", image: "ClaudeIconTrash")
            }
        }
    }

    private func rename(_ session: ClaudeChatSession) {
        store.renameDraft = store.displayTitle(for: session)
        store.sessionToRename = session
    }

    private var shareTitle: String {
        if let active = store.activeSession { return store.displayTitle(for: active) }
        return store.activeSessionTitle ?? "对话"
    }

}

struct ClaudeConversationPreview<Content: View, Footer: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(BoardFont.mixedSans(title, size: 15.5, weight: .semibold))
                .font(BoardFont.sans(15.5, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
                .lineLimit(2)

            content().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            footer()
        }
        .padding(14)
        .padding(.bottom, 4)
        .frame(width: 288, height: 296, alignment: .topLeading)
        .background(ClaudePalette.canvas)
        .clipShape(.rect(cornerRadius: 26))
        .background {
            ClaudeSessionPreviewSurface().allowsHitTesting(false)
        }
    }
}

private struct ClaudeSessionPreview: View {
    let store: ClaudeChatStore
    let session: ClaudeChatSession
    @State private var loadedMessages: [ClaudeChatMessage]?

    private var messages: [ClaudeChatMessage] {
        loadedMessages ?? store.cachedPreview(for: session)
    }

    var body: some View {
        ClaudeConversationPreview(title: store.displayTitle(for: session)) {
            Group {
                if !messages.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            ForEach(messages) { message in
                                ClaudeMessageRow(message: message, isLastAssistant: false, isPreview: true)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom, for: .initialOffset)
                    .scrollIndicators(.hidden)
                    .scrollDisabled(true)
                } else if loadedMessages == nil && store.isConfigured {
                    ClaudeListSkeleton(count: 3, rowHeight: 47)
                } else {
                    Text("暂无消息预览")
                        .font(BoardFont.sans(15))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
            }
        } footer: {
            Text("AI 回复可能存在误差，请自行核验。")
                .font(BoardFont.sans(12))
                .foregroundStyle(ClaudePalette.placeholderInk)
        }
        .task {
            guard messages.isEmpty else { return }
            loadedMessages = await store.loadPreview(for: session)
        }
    }
}

private struct ClaudeSessionPreviewSurface: UIViewRepresentable {
    func makeUIView(context: Context) -> Surface { Surface() }
    func updateUIView(_ uiView: Surface, context: Context) {}

    final class Surface: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // 系统会给自定义菜单预览套一个不透明的宿主，圆角外应显示底层遮罩。
            var responder = next
            while let current = responder {
                if let host = current as? UIViewController {
                    host.view.backgroundColor = .clear
                    return
                }
                responder = current.next
            }
        }
    }
}


struct ClaudeZoomSearchContent<Results: View>: View {
    @Binding var query: String
    let placeholder: String
    @ViewBuilder let results: () -> Results
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ClaudeSearchBar(query: $query, placeholder: placeholder, returnKeyType: .go,
                            autofocus: true, closeAccessibilityLabel: "关闭搜索", onDismiss: { dismiss() })
                .padding(.horizontal, ClaudeSettingsLayout.margin)
                .padding(.top, AppSheetLayout.headerTopInset)
            ScrollView { results().padding(.horizontal, ClaudeSettingsLayout.margin) }
                .scrollDismissesKeyboard(.interactively)
        }
    }
}

/// 同一分区只裁切一次，保留行之间的连续底色和惰性加载。
struct ClaudeZoomSearchGroup<Rows: View>: View {
    var hasLeadingIcon = true
    @ViewBuilder let rows: () -> Rows

    var body: some View {
        Group(subviews: rows()) { children in
            LazyVStack(spacing: 0) {
                ForEach(children) { child in
                    if child.id != children.first?.id {
                        if hasLeadingIcon {
                            ClaudeSettingsLayout.divider
                        } else {
                            ClaudeDivider(leading: ClaudeSettingsLayout.margin, trailing: ClaudeSettingsLayout.margin)
                        }
                    }
                    child
                }
            }
        }
        .claudeCard()
        .clipShape(RoundedRectangle(cornerRadius: ClaudeRadius.card, style: .continuous))
    }
}

struct ClaudeZoomSearchSection: View {
    let title: String

    var body: some View {
        ClaudeSettingsLayout.header(title)
    }
}

extension View {
    func claudeZoomSearch<Content: View>(
        isPresented: Binding<Bool>, id: String, namespace: Namespace.ID,
        onDismiss: @escaping () -> Void, @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            content()
                .presentationDetents([.large])
                .presentationCornerRadius(ClaudeRadius.sheet)
                .presentationDragIndicator(.hidden)
                .presentationBackground(ClaudePalette.searchBackground)
                .navigationTransition(.zoom(sourceID: id, in: namespace))
        }
    }

    func claudeZoomSearchSource(id: String, namespace: Namespace.ID, color: Color, showsRestingFill: Bool = true) -> some View {
        background {
            Circle().fill(showsRestingFill ? color : Color.clear)
                .matchedTransitionSource(id: id, in: namespace) {
                    $0.background(color).clipShape(.rect(cornerRadius: 22))
                }
                .allowsHitTesting(false)
        }
    }
}

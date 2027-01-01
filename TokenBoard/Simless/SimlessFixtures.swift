#if SIMLESS
import SwiftUI

private struct DashboardFixture: View {
    @State private var store = DashboardStore(repository: DemoSnapshotRepository())

    var body: some View {
        DashboardView(store: store, onOpenSidebar: {})
            .task { await store.load() }
    }
}

private struct SettingsFixture: View {
    @State private var store = ClaudeChatStore()
    @State private var dashboardStore = DashboardStore(repository: DemoSnapshotRepository())
    @State private var reminders = QuotaReminderService()

    var body: some View {
        ClaudeSettingsSheet(store: store, dashboardStore: dashboardStore, quotaReminders: reminders)
    }
}

private struct ChatFixture: View {
    @State private var store: ClaudeChatStore
    @FocusState private var isComposerFocused: Bool

    init() {
        let store = ClaudeChatStore()
        store.isDebugProofMode = true
        store.sessions = ClaudeDemoFixtures.proofSessions
        let session = ClaudeChatSession(id: "demo-chat", title: ClaudeDemoFixtures.demoConversationTitle)
        store.activeSessionId = session.id
        store.activeSessionTitle = session.title
        store.messages = ClaudeDemoFixtures.demoMessages
        store.mode = .chat
        _store = State(initialValue: store)
    }

    var body: some View {
        NavigationStack {
            ClaudeChatView(
                store: store,
                isComposerFocused: $isComposerFocused,
                onOpenSidebar: {},
                onGoBack: {}
            )
        }
    }
}

private struct GitOverlayFixture: View {
    let isBusy: Bool

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(0..<10, id: \.self) { idx in
                        HStack {
                            Text("条目 \(idx + 1)")
                                .font(BoardFont.sans(15, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                            Spacer()
                            Text("TokenBoard · main")
                                .font(BoardFont.mono(13))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                        }
                        .padding(14)
                        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 100)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .contentMargins(.top, 14, for: .scrollContent)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(true)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {} label: {
                        ClaudeGlyph.back.sized(ClaudeGlyph.Size.control)
                            .foregroundStyle(ClaudePalette.iconInk)
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("发布 | 继续推送本地代码并安装…")
                            .font(BoardFont.sans(15.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Text("TokenBoard · main")
                            .font(BoardFont.mono(10.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .overlay(alignment: .top) {
                CodeActionLoadingOverlay(
                    statusText: isBusy ? "Generating commit message..." : "Pushed 8e0a14e to origin/main",
                    topPadding: 8,
                    isBusy: isBusy
                )
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
        }
    }
}

private struct UsageDetailFixture: View {
    @State private var store = DashboardStore(repository: DemoSnapshotRepository())

    var body: some View {
        NavigationStack {
            UsageView(store: store)
                .task { await store.load() }
        }
    }
}

private struct SettingsSheetPresentedFixture: View {
    @State private var store = ClaudeChatStore()
    @State private var dashboardStore = DashboardStore(repository: DemoSnapshotRepository())
    @State private var reminders = QuotaReminderService()
    @State private var isPresented = true

    var body: some View {
        Color(ClaudePalette.canvas)
            .ignoresSafeArea()
            .sheet(isPresented: $isPresented) {
                ClaudeSettingsSheet(store: store, dashboardStore: dashboardStore, quotaReminders: reminders)
                    .presentationCornerRadius(ClaudeRadius.sheet)
            }
    }
}

private struct SearchSheetFixture: View {
    @State private var query = ""
    @Environment(\.colorScheme) private var colorScheme
    var code = false

    var body: some View {
        ClaudeZoomSearchContent(query: $query, placeholder: code ? "搜索会话、工作区或分支" : "搜索会话和项目") {
            VStack(alignment: .leading, spacing: 0) {
                ClaudeZoomSearchSection(title: code ? "最近会话" : "最近使用")
                ClaudeZoomSearchGroup(hasLeadingIcon: !code) {
                    ForEach(1...3, id: \.self) { index in
                        if code {
                            CodeSessionRowLabel(
                                title: "示例会话 \(index)", engine: "codex", engineDriver: nil,
                                listStatus: "idle", unread: false, isRegeneratingTitle: false,
                                errorText: nil, draftPreview: nil, project: nil, projectDisplayName: "示例项目",
                                gitBranch: "main", addedLines: 0, removedLines: 0, subagentCount: 0,
                                runningSubagentCount: 0, isPinned: false, isSnoozed: false,
                                activityStartedAt: nil, updatedAt: "", surfaceColor: .clear,
                                colorScheme: colorScheme, isSearchResult: true
                            )
                        } else {
                            ClaudeSettingsRowContent(icon: ClaudeGlyph.chat.image, title: "示例会话 \(index)") {}
                        }
                    }
                }
            }
        }
        .background(ClaudePalette.searchBackground)
        .clipShape(RoundedRectangle(cornerRadius: ClaudeRadius.sheet, style: .continuous))
        .background(Color.black.opacity(0.2).ignoresSafeArea())
    }
}

private struct ImageViewerFixture: View {
    let background: UIColor

    var body: some View {
        let size = CGSize(width: 375, height: 812)
        let image = UIGraphicsImageRenderer(size: size).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        FullscreenImageViewer(image: image, title: "图片-示例.jpg", onDismiss: {})
    }
}

private struct DockBarFixture: View {
    @State private var selected: ClaudeDockTab = .usage

    var body: some View {
        VStack {
            Spacer()
            LiquidGlassDockBar(
                tabs: [.chat, .code, .usage],
                selectedTab: selected,
                triggers: [:],
                reduceMotion: false,
                onSelect: { selected = $0 },
                onLongPress: { _ in }
            )
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ClaudePalette.canvas.ignoresSafeArea())
    }
}

@MainActor
func simlessFixtures(_ r: SimlessRegistry) {
    r.add("用量首页") { DashboardFixture() }
    r.add("用量详情") { UsageDetailFixture() }
    r.add("设置") { SettingsFixture() }
    r.add("搜索弹窗") { SearchSheetFixture() }
    r.add("编程搜索") { SearchSheetFixture(code: true) }
    r.add("图片白底") { ImageViewerFixture(background: .white) }
    r.add("图片黑底") { ImageViewerFixture(background: .black) }
    r.add("设置弹窗") { SettingsSheetPresentedFixture() }
    r.add("底栏") { DockBarFixture() }
    r.add("聊天") { ChatFixture() }
    r.add("推送遮罩") { GitOverlayFixture(isBusy: true) }
    r.add("推送成功") { GitOverlayFixture(isBusy: false) }
}
#endif
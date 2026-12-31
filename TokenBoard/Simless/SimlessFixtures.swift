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
        ClaudeChatView(
            store: store,
            isComposerFocused: $isComposerFocused,
            topInset: 62,
            onOpenSidebar: {},
            onGoBack: {}
        )
    }
}

private struct GitOverlayFixture: View {
    @State private var store = CodeStore()

    init() {
        let s = CodeStore()
        s.isRunningGitAction = true
        s.gitActionProgress = "正在提交并推送…"
        _store = State(initialValue: s)
    }

    var body: some View {
        let topInset: CGFloat = 62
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
        .contentMargins(.top, ClaudeTranscriptLayout.contentTop(topInset: topInset), for: .scrollContent)
        .padding(.top, -topInset)
        .overlay {
            if store.isRunningGitAction {
                CodeActionScrim()
            }
        }
        .overlay(alignment: .top) {
            ClaudeTopHeaderBackdrop(topInset: topInset)
        }
        .overlay(alignment: .top) {
            ClaudeFloatingHeaderBar(
                leading: .back {},
                alignsTitleLeading: true,
                center: {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("发布 | 继续推送本地代码并安装…")
                            .font(BoardFont.sans(15.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(1)
                        Text("TokenBoard · main")
                            .font(BoardFont.mono(10.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                },
                trailing: { EmptyView() }
            )
        }
        .overlay(alignment: .top) {
            if let text = store.gitActionProgress {
                CodeActionStatusPill(statusText: text, isBusy: true)
                    .padding(.top, 54)
                    .padding(.horizontal, 20)
            }
        }
        .background(ClaudePalette.canvas.ignoresSafeArea())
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
    r.add("设置弹窗") { SettingsSheetPresentedFixture() }
    r.add("底栏") { DockBarFixture() }
    r.add("聊天") { ChatFixture() }
    r.add("推送遮罩") { GitOverlayFixture() }
}
#endif
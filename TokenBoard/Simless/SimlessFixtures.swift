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

@MainActor
func simlessFixtures(_ r: SimlessRegistry) {
    r.add("用量首页") { DashboardFixture() }
    r.add("设置") { SettingsFixture() }
    r.add("聊天") { ChatFixture() }
}
#endif

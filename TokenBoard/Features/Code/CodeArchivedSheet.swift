import SwiftUI

/// 已归档会话独立入口，对齐 T3 首页把归档移出筛选器。
struct CodeArchivedSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss
    @State private var restoring: String?

    private var archived: [CodeSessionSummary] { store.archivedSessions }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(archived) { session in
                        row(session)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .overlay {
                if archived.isEmpty {
                    ClaudeEmptyStateView(
                        icon: .archive,
                        title: "暂无已归档的会话",
                        message: "长按会话并选择归档后，会话会收纳在这里。",
                        style: .plain
                    )
                    .padding(.horizontal, 20)
                }
            }
            .appTitledHeader("已归档", leadingLabel: "关闭已归档") { EmptyView() }
        }
        .presentationBackground(ClaudePalette.canvas)
        .task { await store.loadArchivedSessions() }
    }

    private func row(_ session: CodeSessionSummary) -> some View {
        HStack(spacing: 12) {
            CodeHarnessIcon(engine: session.engine, driver: session.engineDriver, size: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.title.isEmpty ? "未命名编程会话" : session.title)
                    .font(BoardFont.sans(15))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Text(session.projectName.isEmpty ? session.engineDisplayName : session.projectName)
                    .font(BoardFont.mono(11))
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button {
                guard restoring == nil else { return }
                restoring = session.id
                Task {
                    defer { restoring = nil }
                    do {
                        try await store.manageSession(id: session.id, action: "restore")
                        await store.loadArchivedSessions()
                    } catch {
                        store.sessionError = error.localizedDescription
                    }
                }
            } label: {
                Text(restoring == session.id ? "恢复中" : "取消归档")
                    .font(BoardFont.sans(13, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
            }
            .buttonStyle(.plain)
            .disabled(restoring != nil)
        }
        .padding(.horizontal, 9)
        .frame(minHeight: 52)
    }
}

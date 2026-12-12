import SwiftUI

/// Mac 上的定时任务：看、开关、立即运行、删除（新建仍在桌面端）。
struct CodeScheduledTasksSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss
    @State private var busy: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 10) {
                    if let error = store.sessionError, !error.isEmpty {
                        Text(error)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.destructive)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .background(ClaudePalette.destructive.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    ForEach(store.scheduledTasks) { task in
                        card(task)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .overlay {
                if store.scheduledTasks.isEmpty {
                    Text("Mac 上还没有定时任务")
                        .font(BoardFont.sans(14))
                        .foregroundStyle(ClaudePalette.placeholderInk)
                }
            }
            .appTitledHeader("定时任务", leadingLabel: "关闭定时任务") { EmptyView() }
        }
        .presentationBackground(ClaudePalette.canvas)
        .task { await store.loadScheduledTasks() }
    }

    private func card(_ task: CodeScheduledTask) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(task.title)
                    .font(BoardFont.sans(15, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(
                    get: { task.enabled },
                    set: { value in
                        guard busy == nil else { return }
                        busy = task.id
                        Task {
                            defer { busy = nil }
                            await store.setScheduledTask(task, enabled: value)
                        }
                    }
                ))
                .labelsHidden()
                .controlSize(.mini)
            }
            Text(task.scheduleText)
                .font(BoardFont.mono(11))
                .foregroundStyle(ClaudePalette.mutedInk)
            if let status = task.lastRunStatus, task.runCount > 0 {
                Text(statusText(status, error: task.lastRunError))
                    .font(BoardFont.sans(11))
                    .foregroundStyle(task.lastRunStatus == "failed" ? ClaudePalette.destructive : ClaudePalette.placeholderInk)
                    .lineLimit(2)
            }
            HStack(spacing: 16) {
                Button("立即运行") {
                    run(task)
                }
                .font(BoardFont.sans(13, weight: .medium))
                .foregroundStyle(BoardTheme.accent)
                .disabled(busy != nil)
                Button("删除", role: .destructive) {
                    busy = task.id
                    Task {
                        defer { busy = nil }
                        await store.deleteScheduledTask(task)
                    }
                }
                .font(BoardFont.sans(13))
                .disabled(busy != nil)
                Spacer()
            }
        }
        .padding(14)
        .claudeCard()
    }

    private func statusText(_ status: String, error: String?) -> String {
        switch status {
        case "failed": return "上次失败：\(error ?? "未知原因")"
        case "succeeded": return "上次运行成功"
        case "running": return "正在运行"
        default: return "上次状态：\(status)"
        }
    }

    private func run(_ task: CodeScheduledTask) {
        busy = task.id
        Task {
            defer { busy = nil }
            await store.runScheduledTaskNow(task)
        }
    }
}

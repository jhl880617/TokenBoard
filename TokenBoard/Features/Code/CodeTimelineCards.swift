import SwiftUI
import UIKit

// MARK: - 线程级结构化事件卡（notification / thread_created / fork / handoff / subagent / proposed_plan / answered QA / resolved approval / checkpoint）

struct CodeThreadEventCard: View {
    let item: CodeTimelineItem
    let event: CodeThreadEventInfo
    let onOpenThread: (String) -> Void
    let onImplementPlan: (_ planId: String, _ freshContext: Bool) async -> Void
    let onHydrateOmitted: () async -> Void

    @State private var isExpanded = false
    @State private var isWorking = false

    var body: some View {
        switch event.eventKind {
        case "notification":
            notificationCard
        case "thread_created", "fork", "subagent":
            threadLinkCard
        case "handoff":
            handoffCard
        case "proposed_plan":
            planActionBar
        case "user_input_answered":
            answeredQuestionsCard
        case "approval_resolved":
            resolvedApprovalCard
        case "checkpoint":
            checkpointCard
        default:
            EmptyView()
        }
    }

    private var notificationCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: notificationIcon)
                    .font(.system(size: 13))
                    .foregroundStyle(notificationTint)
                Text(event.title ?? "通知")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if let detail = event.detail, !detail.isEmpty {
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                    } label: {
                        Text(isExpanded ? "收起" : "详情")
                            .font(BoardFont.sans(12, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(summary)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .textSelection(.enabled)
            }
            if isExpanded, let detail = event.detail, !detail.isEmpty {
                Text(detail)
                    .font(BoardFont.mono(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudePalette.composerPlusFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }

    private var notificationIcon: String {
        switch event.outcome?.lowercased() {
        case "error", "failed": return "exclamationmark.triangle.fill"
        case "success", "completed": return "checkmark.circle.fill"
        default: return "bell.badge.fill"
        }
    }

    private var notificationTint: Color {
        switch event.outcome?.lowercased() {
        case "error", "failed": return ClaudePalette.destructive
        case "success", "completed": return ClaudePalette.statusGreen
        default: return BoardTheme.accent
        }
    }

    private var threadLinkCard: some View {
        let icon: String = switch event.eventKind {
        case "fork": "arrow.triangle.branch"
        case "subagent": "person.2.fill"
        default: "plus.bubble.fill"
        }
        let kindTag: String = switch event.eventKind {
        case "fork": "分叉会话"
        case "subagent": "子代理会话"
        default: "新建会话"
        }
        return Button {
            guard let targetId = event.targetThreadId, !targetId.isEmpty else { return }
            ClaudeHaptics.selection()
            onOpenThread(targetId)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(BoardTheme.accent)
                    .frame(width: 28, height: 28)
                    .background(BoardTheme.accent.opacity(0.12), in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(kindTag)
                            .font(BoardFont.sans(11.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                        if let model = event.targetModel, !model.isEmpty {
                            Text(model)
                                .font(BoardFont.mono(11))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .lineLimit(1)
                        }
                    }
                    Text(event.title ?? "打开目标会话")
                        .font(BoardFont.sans(13.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                    if let summary = event.summary, !summary.isEmpty {
                        Text(summary)
                            .font(BoardFont.sans(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 4)
                if event.outcome == "running" || event.outcome == "in_progress" {
                    ProgressView().controlSize(.mini)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
        .disabled(event.targetThreadId == nil)
    }

    private var handoffCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BoardTheme.accent)
                Text(event.title ?? "上下文已移交")
                    .font(BoardFont.sans(13.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer(minLength: 4)
                if let model = event.targetModel, !model.isEmpty {
                    Text(model)
                        .font(BoardFont.mono(11))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(1)
                }
            }
            if let summary = event.summary, !summary.isEmpty {
                Text(summary)
                    .font(BoardFont.sans(12.5))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .lineLimit(isExpanded ? nil : 3)
                if summary.count > 120 {
                    Button(isExpanded ? "收起摘要" : "展开摘要") {
                        withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                    }
                    .font(BoardFont.sans(12, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(12)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.75)
        )
    }

    private var planActionBar: some View {
        let status = event.planStatus ?? "proposed"
        let isImplemented = status == "implemented" || status == "completed"
        let isStreaming = status == "streaming"
        return HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: isImplemented ? "checkmark.circle.fill" : "list.bullet.clipboard")
                    .font(.system(size: 13))
                    .foregroundStyle(isImplemented ? ClaudePalette.statusGreen : BoardTheme.accent)
                Text(isImplemented ? "计划已实施" : (isStreaming ? "正在生成计划…" : "待确认实施计划"))
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
            }
            Spacer(minLength: 4)
            if let planId = event.planId, !planId.isEmpty, !isImplemented, !isStreaming {
                Menu {
                    Button {
                        Task {
                            isWorking = true
                            await onImplementPlan(planId, false)
                            isWorking = false
                        }
                    } label: {
                        Label("在当前上下文实施", systemImage: "play.fill")
                    }
                    Button {
                        Task {
                            isWorking = true
                            await onImplementPlan(planId, true)
                            isWorking = false
                        }
                    } label: {
                        Label("清空旧上下文后实施", systemImage: "sparkles")
                    }
                } label: {
                    HStack(spacing: 5) {
                        if isWorking {
                            ProgressView().controlSize(.mini).tint(.white)
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 11))
                        }
                        Text("按计划实施")
                            .font(BoardFont.sans(12.5, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(BoardTheme.accent, in: Capsule())
                }
                .disabled(isWorking)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(BoardTheme.accent.opacity(isImplemented ? 0.2 : 0.35), lineWidth: 0.8)
        )
    }

    private var answeredQuestionsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.bubble.fill")
                    .font(.system(size: 12.5))
                    .foregroundStyle(ClaudePalette.statusGreen)
                Text(event.title ?? "已回答提问")
                    .font(BoardFont.sans(12.5, weight: .semibold))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(event.answeredPairs ?? []) { pair in
                VStack(alignment: .leading, spacing: 2) {
                    Text(pair.question)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(pair.answer)
                        .font(BoardFont.sans(13.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.75)
        )
    }

    private var resolvedApprovalCard: some View {
        let outcome = event.outcome?.lowercased() ?? ""
        let accepted = outcome.contains("accept") || outcome == "completed" || outcome == "approved"
        let label = accepted ? "已允许" : (outcome.contains("cancel") ? "已取消" : "已拒绝")
        return HStack(spacing: 8) {
            Image(systemName: accepted ? "checkmark.shield.fill" : "xmark.shield")
                .font(.system(size: 12.5))
                .foregroundStyle(accepted ? ClaudePalette.statusGreen : ClaudePalette.secondaryInk)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(event.title ?? "审批") · \(label)")
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                if let summary = event.summary, !summary.isEmpty {
                    Text(summary)
                        .font(BoardFont.sans(12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }

    private var checkpointCard: some View {
        let count = event.fileCount ?? event.files?.count ?? 0
        let added = event.additions ?? 0
        let removed = event.deletions ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Button {
                ClaudeHaptics.selection()
                withAnimation(.snappy(duration: 0.18)) { isExpanded.toggle() }
                if isExpanded && (event.filesOmitted == true || (event.files?.isEmpty ?? true)) {
                    Task {
                        isWorking = true
                        await onHydrateOmitted()
                        isWorking = false
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "flag.checkered")
                        .font(.system(size: 12))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text("检查点 · \(count) 个文件")
                        .font(BoardFont.sans(12.5, weight: .medium))
                        .foregroundStyle(ClaudePalette.ink)
                    if added > 0 || removed > 0 {
                        HStack(spacing: 4) {
                            Text("+\(added)").foregroundStyle(ClaudePalette.statusGreen)
                            Text("-\(removed)").foregroundStyle(ClaudePalette.destructive)
                        }
                        .font(BoardFont.mono(11.5, weight: .semibold))
                    }
                    Spacer(minLength: 4)
                    if isWorking {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded, let files = event.files, !files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files.prefix(30), id: \.self) { file in
                        Text(file)
                            .font(BoardFont.mono(11.5))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.7)
        )
    }
}

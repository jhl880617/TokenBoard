import SwiftUI

// MARK: - Workflow 数据模型

struct CodeWorkflowCounts: Sendable, Equatable {
    var needsYou: Int = 0
    var active: Int = 0
    var total: Int = 0

    var badgeCount: Int {
        needsYou > 0 ? needsYou : active
    }
}

struct CodeWorkflowQuestion: Identifiable, Sendable, Equatable {
    let id: String
    let runId: String
    let name: String
    let title: String
    let prompt: String
    let choices: [String]
    let createdAt: String?
}

struct CodeWorkflowRun: Identifiable, Sendable, Equatable {
    let id: String
    let workflowName: String
    let title: String
    let status: String
    let summary: String?
    let currentStep: String?
    let updatedAt: String?
    let createdAt: String?

    var isActive: Bool {
        ["running", "waiting", "paused"].contains(status.lowercased())
    }

    var needsAttention: Bool {
        ["waiting", "paused"].contains(status.lowercased())
    }

    var canResume: Bool {
        ["paused", "stopped"].contains(status.lowercased())
    }

    var canCancel: Bool {
        ["running", "waiting", "paused"].contains(status.lowercased())
    }

    var statusLabel: String {
        switch status.lowercased() {
        case "running": return "运行中"
        case "waiting": return "等待你"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "stopped": return "已中止"
        case "skipped": return "已跳过"
        case "cancelled": return "已取消"
        default: return status.isEmpty ? "未知" : status
        }
    }

    var statusColor: Color {
        switch status.lowercased() {
        case "running": return BoardTheme.accent
        case "waiting": return ClaudePalette.claudeCoral
        case "completed": return ClaudePalette.statusGreen
        case "stopped": return ClaudePalette.destructive
        default: return ClaudePalette.secondaryInk
        }
    }
}

struct CodeWorkflowStep: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let status: String
    let summary: String?
}

struct CodeWorkflowDetail: Sendable, Equatable {
    let run: CodeWorkflowRun
    let steps: [CodeWorkflowStep]
    let questions: [CodeWorkflowQuestion]
}

// MARK: - 工作流监控与人工审批页

struct CodeWorkflowsSheet: View {
    @Bindable var store: CodeStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedRunID: String?
    @State private var detail: CodeWorkflowDetail?
    @State private var isLoadingDetail = false
    @State private var reasonByQuestionID: [String: String] = [:]
    @State private var busyQuestionIDs: Set<String> = []
    @State private var busyRunIDs: Set<String> = []

    private var isConnected: Bool { store.linkPhase.isConnected }

    var body: some View {
        NavigationStack {
            ScrollView {
                if isConnected {
                    VStack(alignment: .leading, spacing: 14) {
                        if let error = store.workflowError {
                            Text(error)
                                .font(BoardFont.sans(13))
                                .foregroundStyle(ClaudePalette.destructive)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .claudeCard()
                        }

                        if !store.workflowQuestions.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                sectionHeader("待你审批", count: store.workflowQuestions.count, tint: ClaudePalette.claudeCoral)
                                ForEach(store.workflowQuestions) { question in
                                    questionCard(question)
                                }
                            }
                        }

                        VStack(alignment: .leading, spacing: 10) {
                            sectionHeader("工作流运行记录", count: store.workflowRuns.count, tint: ClaudePalette.secondaryInk)
                            if store.workflowRuns.isEmpty {
                                ClaudeEmptyStateView(
                                    icon: .code,
                                    title: "暂无工作流运行",
                                    message: "在桌面端 T3 启动的工作流会自动同步到这里，你可以实时查看进度并处理人工审批。",
                                    style: .plain
                                )
                                .padding(.top, 20)
                            } else {
                                ForEach(store.workflowRuns) { run in
                                    runCard(run)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 28)
                }
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .overlay {
                if !isConnected {
                    ClaudeEmptyStateView(
                        icon: .wifi,
                        title: "未连接 T3",
                        message: "请先在 Mac 上启动 T3 Code 并建立连接后再查看工作流运行与审批。",
                        style: .plain
                    )
                    .padding(.horizontal, 20)
                }
            }
            .navigationTitle("工作流")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(BoardFont.sans(15, weight: .medium))
                }
            }
            .task {
                guard isConnected else { return }
                await store.observeWorkflows()
            }
            .sheet(item: Binding(
                get: { selectedRunID.map { IdentifiableString(value: $0) } },
                set: { selectedRunID = $0?.value }
            )) { wrapped in
                workflowDetailSheet(runID: wrapped.value)
            }
        }
    }

    private func sectionHeader(_ title: String, count: Int, tint: Color) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(BoardFont.sans(13, weight: .semibold))
                .foregroundStyle(ClaudePalette.secondaryInk)
            if count > 0 {
                Text("\(count)")
                    .font(BoardFont.mono(11.5, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(tint.opacity(0.12), in: Capsule())
            }
            Spacer()
        }
        .padding(.horizontal, 4)
    }

    private func questionCard(_ question: CodeWorkflowQuestion) -> some View {
        let isBusy = busyQuestionIDs.contains(question.id)
        let reasonBinding = Binding<String>(
            get: { reasonByQuestionID[question.id] ?? "" },
            set: { reasonByQuestionID[question.id] = $0 }
        )
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(ClaudePalette.claudeCoral)
                    .frame(width: 8, height: 8)
                Text(question.title.isEmpty ? question.name : question.title)
                    .font(BoardFont.sans(15, weight: .semibold))
                    .foregroundStyle(ClaudePalette.ink)
                Spacer()
            }

            if !question.prompt.isEmpty {
                Text(question.prompt)
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.mutedInk)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextField("可选备注或原因…", text: reasonBinding)
                .font(BoardFont.sans(14))
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(ClaudePalette.composerPlusFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            let choices = question.choices.isEmpty ? ["approve", "reject"] : question.choices
            FlowChoiceRow(choices: choices, isBusy: isBusy) { choice in
                Task {
                    busyQuestionIDs.insert(question.id)
                    let reason = reasonByQuestionID[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    await store.answerWorkflowQuestion(
                        runId: question.runId,
                        name: question.name,
                        choice: choice,
                        reason: (reason?.isEmpty == false ? reason : nil)
                    )
                    busyQuestionIDs.remove(question.id)
                }
            }
        }
        .padding(14)
        .claudeCard()
    }

    private func runCard(_ run: CodeWorkflowRun) -> some View {
        let isBusy = busyRunIDs.contains(run.id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                ClaudeHaptics.impact()
                selectedRunID = run.id
                detail = nil
                Task {
                    isLoadingDetail = true
                    detail = await store.fetchWorkflowDetail(runId: run.id)
                    isLoadingDetail = false
                }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(run.title.isEmpty ? run.workflowName : run.title)
                            .font(BoardFont.sans(15, weight: .semibold))
                            .foregroundStyle(ClaudePalette.ink)
                            .lineLimit(2)
                        Spacer(minLength: 6)
                        Text(run.statusLabel)
                            .font(BoardFont.sans(11.5, weight: .semibold))
                            .foregroundStyle(run.statusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(run.statusColor.opacity(0.12), in: Capsule())
                    }

                    if !run.workflowName.isEmpty && run.workflowName != run.title {
                        Text(run.workflowName)
                            .font(BoardFont.mono(12))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .lineLimit(1)
                    }

                    if let step = run.currentStep, !step.isEmpty {
                        Text("当前步骤：\(step)")
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.mutedInk)
                            .lineLimit(2)
                    } else if let summary = run.summary, !summary.isEmpty {
                        Text(summary)
                            .font(BoardFont.sans(13))
                            .foregroundStyle(ClaudePalette.mutedInk)
                            .lineLimit(2)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if run.canResume || run.canCancel {
                ClaudeDivider()
                HStack(spacing: 10) {
                    if run.canResume {
                        Button {
                            ClaudeHaptics.impact()
                            Task {
                                busyRunIDs.insert(run.id)
                                await store.resumeWorkflow(runId: run.id)
                                busyRunIDs.remove(run.id)
                            }
                        } label: {
                            Text("继续执行")
                                .font(BoardFont.sans(13, weight: .medium))
                                .foregroundStyle(BoardTheme.accent)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(BoardTheme.accent.opacity(0.12), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }

                    if run.canCancel {
                        Button {
                            ClaudeHaptics.impact()
                            Task {
                                busyRunIDs.insert(run.id)
                                await store.cancelWorkflow(runId: run.id)
                                busyRunIDs.remove(run.id)
                            }
                        } label: {
                            Text("取消")
                                .font(BoardFont.sans(13, weight: .medium))
                                .foregroundStyle(ClaudePalette.destructive)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(ClaudePalette.destructive.opacity(0.10), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }

                    Spacer()

                    if isBusy {
                        ProgressView().controlSize(.mini)
                    }
                }
            }
        }
        .padding(14)
        .claudeCard()
    }

    @ViewBuilder
    private func workflowDetailSheet(runID: String) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isLoadingDetail && detail == nil {
                        ProgressView("加载步骤中…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else if let detail {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(detail.run.title.isEmpty ? detail.run.workflowName : detail.run.title)
                                .font(BoardFont.sans(17, weight: .semibold))
                                .foregroundStyle(ClaudePalette.ink)
                            Text("状态：\(detail.run.statusLabel)")
                                .font(BoardFont.sans(13.5, weight: .medium))
                                .foregroundStyle(detail.run.statusColor)
                            if let summary = detail.run.summary, !summary.isEmpty {
                                Text(summary)
                                    .font(BoardFont.sans(14))
                                    .foregroundStyle(ClaudePalette.mutedInk)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .claudeCard()

                        if !detail.steps.isEmpty {
                            sectionHeader("执行步骤", count: detail.steps.count, tint: ClaudePalette.secondaryInk)
                            VStack(spacing: 8) {
                                ForEach(detail.steps) { step in
                                    HStack(alignment: .top, spacing: 10) {
                                        Circle()
                                            .fill(stepColor(step.status))
                                            .frame(width: 8, height: 8)
                                            .padding(.top, 6)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(step.name)
                                                .font(BoardFont.sans(14.5, weight: .medium))
                                                .foregroundStyle(ClaudePalette.ink)
                                            if let summary = step.summary, !summary.isEmpty {
                                                Text(summary)
                                                    .font(BoardFont.sans(13))
                                                    .foregroundStyle(ClaudePalette.mutedInk)
                                            }
                                        }
                                        Spacer()
                                        Text(step.status)
                                            .font(BoardFont.mono(11.5))
                                            .foregroundStyle(ClaudePalette.secondaryInk)
                                    }
                                    .padding(12)
                                    .claudeCard()
                                }
                            }
                        }
                    } else {
                        Text("未能获取工作流详情。")
                            .font(BoardFont.sans(14))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 36)
                    }
                }
                .padding(16)
            }
            .background(ClaudePalette.canvas.ignoresSafeArea())
            .navigationTitle("工作流详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { selectedRunID = nil }
                }
            }
        }
    }

    private func stepColor(_ status: String) -> Color {
        switch status.lowercased() {
        case "running", "active": return BoardTheme.accent
        case "completed", "succeeded", "done": return ClaudePalette.statusGreen
        case "failed", "error": return ClaudePalette.destructive
        case "waiting", "paused": return ClaudePalette.claudeCoral
        default: return ClaudePalette.secondaryInk
        }
    }
}

private struct IdentifiableString: Identifiable {
    let value: String
    var id: String { value }
}

private struct FlowChoiceRow: View {
    let choices: [String]
    let isBusy: Bool
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(choices, id: \.self) { choice in
                    let isDestructive = choice.lowercased().contains("reject")
                        || choice.lowercased().contains("deny")
                        || choice.lowercased().contains("cancel")
                    let isPrimary = choice.lowercased().contains("approve")
                        || choice.lowercased().contains("accept")
                        || choice.lowercased().contains("continue")
                        || choices.first == choice
                    Button {
                        ClaudeHaptics.impact()
                        onSelect(choice)
                    } label: {
                        Text(displayChoice(choice))
                            .font(BoardFont.sans(13.5, weight: .semibold))
                            .foregroundStyle(
                                isDestructive ? ClaudePalette.destructive
                                : (isPrimary ? .white : ClaudePalette.ink)
                            )
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(
                                isDestructive ? ClaudePalette.destructive.opacity(0.12)
                                : (isPrimary ? BoardTheme.accent : ClaudePalette.composerPlusFill),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
        }
    }

    private func displayChoice(_ raw: String) -> String {
        switch raw.lowercased() {
        case "approve", "accept": return "批准"
        case "reject", "decline", "deny": return "拒绝"
        case "continue", "resume": return "继续"
        case "cancel": return "取消"
        default: return raw
        }
    }
}

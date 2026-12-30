import SwiftUI
import UIKit

struct IdentifiableCodeText: Identifiable {
    let id = UUID()
    let text: String
}

/// 时间线正文单独成视图：输入区每次按键只重算输入区，不再拖动整条 transcript。
struct CodeSessionTranscriptContent: View {
    /// 滚到底用的锚点：ScrollViewReader 只认稳定 id，比 ScrollPosition(edge:) 稳。
    static let bottomAnchor = "code-bottom-anchor"

    /// 参考 T3 长对话折叠策略：按最近消息体量自适应决定首屏展开段数（4~8 段），
    /// 避免首帧挂载过多重型 Markdown/代码块，同时保证屏幕内内容充实。
    static func initialVisibleGroupCount(for groups: [CodeTimelineGroup]) -> Int {
        guard !groups.isEmpty else { return 6 }
        let minGroups = 4
        let maxGroups = 8
        let charBudget = 4_500
        var count = 0
        var budgetUsed = 0
        for group in groups.reversed() {
            count += 1
            if group.isResponse {
                budgetUsed += 200
                for item in group.items where group.visibleCompletedIDs.contains(item.id) {
                    budgetUsed += item.text.utf16.count
                }
            } else {
                budgetUsed += 120
                for item in group.items {
                    budgetUsed += item.text.utf16.count
                }
            }
            if count >= maxGroups || (count >= minGroups && budgetUsed >= charBudget) {
                break
            }
        }
        return max(minGroups, count)
    }

    @Bindable var store: CodeStore
    let sessionID: String
    let isRunning: Bool
    let engineDisplayName: String
    /// 会话项目根，用于把相对路径解析成可点的文件链接。
    let fileRoot: String?
    @Binding var expandedAutomationIDs: Set<String>
    @Binding var copiedItemID: String?
    @Binding var activityID: String?
    @Binding var previewImage: IdentifiablePreviewImage?
    @Binding var previewFileURL: URL?
    @Binding var selectingText: IdentifiableCodeText?
    @Binding var sharingText: IdentifiableCodeText?
    @Binding var showsScheduledTasks: Bool
    let visibleGroupRange: Range<Int>
    var activeSearchGroupID: String? = nil
    var matchedSearchGroupIDs: Set<String> = []
    var onOpenThread: ((String) -> Void)? = nil
    let onLoadOlderHistory: () -> Void
    let onLoadNewerHistory: () -> Void

    @AppStorage(ClaudeConversationFontSize.preferenceKey) private var conversationFontSizeRaw = ClaudeConversationFontSize.standard.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var conversationFontScale: String {
        ClaudeConversationFontSize.resolved(from: conversationFontSizeRaw).rawValue
    }

    private var groups: [CodeTimelineGroup] { store.timelineGroups }

    var body: some View {
        // 固定使用 VStack + 有界尾部窗口：进页只排版最近一段（不卡），全量真实高度（上滑绝不跳变），不切容器也不触发 iOS 26 LazyVStack 白屏。
        let allGroups = groups
        let range = visibleGroupRange.clamped(to: allGroups.indices)
        let visibleGroups = Array(allGroups[range])
        VStack(alignment: .leading, spacing: 14) {
            transcriptItems(visibleGroups, hasOlder: range.lowerBound > 0, hasNewer: range.upperBound < allGroups.count)
        }
    }

    @ViewBuilder
    private func transcriptItems(_ currentGroups: [CodeTimelineGroup], hasOlder: Bool, hasNewer: Bool) -> some View {
        if store.linkPhase.isBusy, store.sessionError != nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text(reconnectingHintText)
                    .font(BoardFont.sans(13))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                ClaudePalette.surface,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(ClaudePalette.border.opacity(0.45), lineWidth: 0.5)
            }
        } else if let err = store.sessionError {
            Text(err)
                .font(BoardFont.sans(13))
                .foregroundStyle(ClaudePalette.destructive)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    ClaudePalette.destructive.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
        }

        if hasOlder || store.hasMoreHistory || store.isLoadingOlderHistory {
            historyButton(older: true)
        }

        let waitingForHistory = store.isSessionLoading && currentGroups.isEmpty
        if waitingForHistory {
            HStack(spacing: 10) {
                ProgressView()
                Text(loadingTimelineHintText)
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        } else if currentGroups.isEmpty {
            emptyConversationHint
        } else {
            conversationRows(currentGroups, includesLatest: !hasNewer)
            if hasNewer { historyButton(older: false) }
        }

        Color.clear
            .frame(height: 20)
            .id(Self.bottomAnchor)
    }

    private var reconnectingHintText: String {
        switch store.linkPhase {
        case .reconnecting(let attempt):
            return attempt <= 1 ? "连接波动，正在自动重连…" : "连接波动，正在自动重连（第 \(attempt) 次）…"
        case .connecting:
            return "正在连接主机…"
        default:
            return "正在重新连接…"
        }
    }

    private var loadingTimelineHintText: String {
        switch store.linkPhase {
        case .connecting:
            return "正在连接主机…"
        case .reconnecting(let attempt):
            return attempt <= 1 ? "正在重连主机…" : "正在重连主机（第 \(attempt) 次）…"
        default:
            return "正在载入会话时间线…"
        }
    }

    private func historyButton(older: Bool) -> some View {
        HStack {
            Spacer()
            Button {
                ClaudeHaptics.impact()
                if older { onLoadOlderHistory() } else { onLoadNewerHistory() }
            } label: {
                HStack(spacing: 7) {
                    if older && store.isLoadingOlderHistory {
                        ProgressView().controlSize(.mini)
                        Text("正在加载更早的活动…")
                    } else {
                        (older ? ClaudeGlyph.up : ClaudeGlyph.down).sized(12)
                        Text(older ? "加载更早的活动" : "加载较新的活动")
                    }
                }
                .font(BoardFont.sans(13.5, weight: .medium))
                .foregroundStyle(ClaudePalette.ink)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(ClaudePalette.surface, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(ClaudePalette.border.opacity(0.45), lineWidth: 0.5)
                }
                .shadow(color: .black.opacity(0.04), radius: 8, y: 2)
                // 利用上下留白扩大点击范围，保持胶囊和相邻消息的位置不变。
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.claudePress)
            .disabled(store.isLoadingOlderHistory)
            .padding(.vertical, -5)
            Spacer()
        }
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var emptyConversationHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(engineDisplayName) 会话已就绪")
                .font(BoardFont.sans(16, weight: .semibold))
                .foregroundStyle(ClaudePalette.ink)
            Text("在这里发送消息，CLI 会在选定的 Mac 工作区运行。")
                .font(BoardFont.sans(13.5))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .lineSpacing(4)
        }
        .padding(16)
        .claudeCard()
        .padding(.top, 24)
    }

    // MARK: - Timeline Items

    @ViewBuilder
    private func userAttachments(_ item: CodeTimelineItem) -> some View {
        if let attachments = item.attachments, !attachments.isEmpty {
            CodeAttachmentRichStrip(
                store: store,
                attachments: attachments,
                alignment: .trailing,
                onPreviewImage: { image, name in
                    previewImage = IdentifiablePreviewImage(image: image, title: name)
                },
                onPreviewFileURL: { url in
                    previewFileURL = url
                }
            )
        }
    }

    @ViewBuilder
    private func conversationRows(_ groups: [CodeTimelineGroup], includesLatest: Bool) -> some View {
        let lastGroupID = includesLatest ? groups.last?.id : nil
        ForEach(groups) { group in
            Group {
                if group.isResponse {
                    let copiedInGroup: String? = if let copiedItemID, group.items.contains(where: { $0.id == copiedItemID }) {
                        copiedItemID
                    } else {
                        nil
                    }
                    CodeResponseGroupRow(
                        store: store,
                        sessionID: sessionID,
                        group: group,
                        running: isRunning && lastGroupID == group.id,
                        fileRoot: fileRoot,
                        bodySize: ClaudeChatTypography.bodySize,
                        fontScale: conversationFontScale,
                        copiedItemIDInGroup: copiedInGroup,
                        onOpenActivity: { activityID = group.id },
                        onOpenThread: { targetId in
                            if let onOpenThread {
                                onOpenThread(targetId)
                            } else {
                                Task { await store.openSession(targetId) }
                            }
                        },
                        onPreviewImage: { image, name in
                            previewImage = IdentifiablePreviewImage(image: image, title: name)
                        },
                        onPreviewFileURL: { url in
                            previewFileURL = url
                        },
                        onCopy: { item in
                            UIPasteboard.general.string = item.text
                            ClaudeHaptics.impact()
                            withAnimation(ClaudeMotion.quick) { copiedItemID = item.id }
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                if copiedItemID == item.id {
                                    withAnimation(ClaudeMotion.quick) { copiedItemID = nil }
                                }
                            }
                        },
                        onSelectText: { text in
                            ClaudeHaptics.impact()
                            selectingText = IdentifiableCodeText(text: text)
                        },
                        onShareText: { text in
                            ClaudeHaptics.impact()
                            sharingText = IdentifiableCodeText(text: text)
                        }
                    )
                    .equatable()
                } else if let item = group.items.first {
                    timelineRow(item)
                }
            }
            .padding(.horizontal, matchedSearchGroupIDs.contains(group.id) ? 6 : 0)
            .padding(.vertical, matchedSearchGroupIDs.contains(group.id) ? 6 : 0)
            .background {
                if activeSearchGroupID == group.id {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(BoardTheme.accent.opacity(0.08))
                }
            }
            .overlay {
                if activeSearchGroupID == group.id {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(BoardTheme.accent.opacity(0.55), lineWidth: 1.2)
                } else if matchedSearchGroupIDs.contains(group.id) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(BoardTheme.accent.opacity(0.24), lineWidth: 0.75)
                }
            }
            .id(group.id)
        }
        if includesLatest, isRunning, groups.last?.isResponse != true {
            ClaudeActivityRow(title: "正在处理…", isRunning: true) {
                activityID = groups.last?.id ?? sessionID
            }
        }
    }

    @ViewBuilder
    private func timelineRow(_ item: CodeTimelineItem) -> some View {
        switch item.role {
        case "user":
            if item.isAutomationMessage {
                automationUserBubble(item)
            } else if item.isCrossThreadAgentMessage {
                agentUserBubble(item)
            } else {
                VStack(alignment: .trailing, spacing: 4) {
                    if item.sourceClient == "desktop" {
                        Text("Mac 上的 T3")
                            .font(BoardFont.sans(11, weight: .medium))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .padding(.trailing, 4)
                    }
                    userAttachments(item)
                    if !item.text.isEmpty {
                        HStack {
                            Spacer(minLength: 42)
                            ClaudeUserBubble(
                                text: item.text,
                                fontSize: ClaudeChatTypography.bodySize
                            )
                            .contentShape(.contextMenuPreview, ClaudeUserBubble.shape)
                            .contextMenu {
                                Button {
                                    UIPasteboard.general.string = item.text
                                    ClaudeHaptics.impact()
                                } label: {
                                    Label("复制", image: "ClaudeIconCopy")
                                }
                                Button {
                                    ClaudeHaptics.impact()
                                    sharingText = IdentifiableCodeText(text: item.text)
                                } label: {
                                    Label("发送到", image: "ClaudeIconMessageForward")
                                }
                                Button {
                                    ClaudeHaptics.impact()
                                    selectingText = IdentifiableCodeText(text: item.text)
                                } label: {
                                    Label("选择文本", image: "ClaudeIconMessageSelection")
                                }
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case "compaction", "notice":
            CodeNoticeRichRow(item: item)
        default:
            EmptyView()
        }
    }



    @ViewBuilder
    private func automationUserBubble(_ item: CodeTimelineItem) -> some View {
        let expanded = expandedAutomationIDs.contains(item.id)
        let resolvedTitle = item.scheduledTaskId.flatMap { taskID in
            store.scheduledTasks.first(where: { $0.id == taskID })?.title
        } ?? item.automationTitle ?? firstNonEmptyLine(item.text)
        let summary = resolvedTitle.isEmpty ? "定时触发执行" : resolvedTitle

        VStack(alignment: .trailing, spacing: 4) {
            userAttachments(item)
            HStack {
                Spacer(minLength: expanded ? 24 : 42)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        ClaudeHaptics.impact()
                        withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                            if expanded {
                                expandedAutomationIDs.remove(item.id)
                            } else {
                                expandedAutomationIDs.insert(item.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 7) {
                            Image("ClaudeIconHistory")
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 15, height: 15)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Text("自动化")
                                .font(BoardFont.sans(13.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Text(summary)
                                .font(BoardFont.sans(14.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            ClaudeGlyph.chevron.sized(11)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expanded {
                        ClaudeDivider(leading: 14, trailing: 14)
                        VStack(alignment: .leading, spacing: 10) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(BoardFont.sans(14.5))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if item.scheduledTaskId != nil {
                                HStack {
                                    Spacer()
                                    Button("查看定时任务") {
                                        ClaudeHaptics.impact()
                                        showsScheduledTasks = true
                                    }
                                    .font(BoardFont.sans(12.5, weight: .medium))
                                    .foregroundStyle(BoardTheme.accent)
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                    }
                }
                .background(ClaudePalette.warmSand, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(ClaudePalette.border.opacity(0.6), lineWidth: 0.5)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    @ViewBuilder
    private func agentUserBubble(_ item: CodeTimelineItem) -> some View {
        let expanded = expandedAutomationIDs.contains(item.id)
        let senderTitle = resolvedSenderThreadTitle(for: item)
        let previewLine = firstNonEmptyLine(item.text)

        VStack(alignment: .trailing, spacing: 4) {
            if expanded {
                userAttachments(item)
            }
            HStack {
                Spacer(minLength: expanded ? 24 : 42)
                VStack(alignment: .leading, spacing: 0) {
                    Button {
                        ClaudeHaptics.impact()
                        withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
                            if expanded {
                                expandedAutomationIDs.remove(item.id)
                            } else {
                                expandedAutomationIDs.insert(item.id)
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bubble.left.and.bubble.right")
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Text(senderTitle)
                                .font(BoardFont.sans(13.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineLimit(1)
                                .layoutPriority(1)
                            if !expanded, !previewLine.isEmpty {
                                Text(previewLine)
                                    .font(BoardFont.sans(13.5))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 4)
                            ClaudeGlyph.chevron.sized(11)
                                .foregroundStyle(ClaudePalette.secondaryInk)
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if expanded {
                        ClaudeDivider(leading: 14, trailing: 14)
                        VStack(alignment: .leading, spacing: 10) {
                            if !item.text.isEmpty {
                                Text(item.text)
                                    .font(BoardFont.sans(14.5))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineSpacing(4)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if let tid = item.senderThreadId, !tid.isEmpty, let onOpenThread {
                                HStack {
                                    Spacer()
                                    Button {
                                        ClaudeHaptics.selection()
                                        onOpenThread(tid)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: "arrow.up.right.square")
                                                .font(.system(size: 11.5))
                                            Text("打开来源会话")
                                                .font(BoardFont.sans(12.5, weight: .medium))
                                        }
                                        .foregroundStyle(BoardTheme.accent)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                    }
                }
                .background(ClaudePalette.warmSand, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(ClaudePalette.border.opacity(0.6), lineWidth: 0.5)
                }
                .contextMenu {
                    if !item.text.isEmpty {
                        Button {
                            UIPasteboard.general.string = item.text
                            ClaudeHaptics.impact()
                        } label: {
                            Label("复制", image: "ClaudeIconCopy")
                        }
                        Button {
                            ClaudeHaptics.impact()
                            sharingText = IdentifiableCodeText(text: item.text)
                        } label: {
                            Label("发送到", image: "ClaudeIconMessageForward")
                        }
                        Button {
                            ClaudeHaptics.impact()
                            selectingText = IdentifiableCodeText(text: item.text)
                        } label: {
                            Label("选择文本", image: "ClaudeIconMessageSelection")
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func resolvedSenderThreadTitle(for item: CodeTimelineItem) -> String {
        if let tid = item.senderThreadId, !tid.isEmpty {
            if let title = store.sessions.first(where: { $0.id == tid })?.title,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title
            }
            if let title = store.archivedSessions.first(where: { $0.id == tid })?.title,
               !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return title
            }
        }
        if let linked = item.senderThreadTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !linked.isEmpty {
            return linked
        }
        return "Agent"
    }

    private func firstNonEmptyLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }
}

/// 独立 Equatable 回复行：流式输出或复制某一条时，其他未变化的历史回复完全跳过 SwiftUI body 重算。
private struct CodeResponseGroupRow: View, Equatable {
    let store: CodeStore
    let sessionID: String
    let group: CodeTimelineGroup
    let running: Bool
    let fileRoot: String?
    let bodySize: CGFloat
    let fontScale: String
    let copiedItemIDInGroup: String?
    let onOpenActivity: () -> Void
    let onOpenThread: (String) -> Void
    let onPreviewImage: (UIImage, String) -> Void
    let onPreviewFileURL: (URL) -> Void
    let onCopy: (CodeTimelineItem) -> Void
    let onSelectText: (String) -> Void
    let onShareText: (String) -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionID == rhs.sessionID
            && lhs.group == rhs.group
            && lhs.running == rhs.running
            && lhs.fileRoot == rhs.fileRoot
            && lhs.bodySize == rhs.bodySize
            && lhs.fontScale == rhs.fontScale
            && lhs.copiedItemIDInGroup == rhs.copiedItemIDInGroup
    }

    var body: some View {
        let tools = running ? group.items.compactMap(\.toolCall) : group.tools
        let visibleIDs = running
            ? CodeTimelineItem.visibleResponseItemIDs(in: group.items, isRunning: true)
            : group.visibleCompletedIDs
        let hasFoldedProcess = running
            ? group.items.contains { item in
                !item.thinking.isEmpty || (
                    item.role == "assistant"
                        && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        && !visibleIDs.contains(item.id)
                )
            }
            : group.hasFoldedProcessCompleted
        let showsActivity = running || !tools.isEmpty || hasFoldedProcess
        let elapsed = running ? groupElapsedLabel(for: group.items) : group.elapsedLabel
        VStack(alignment: .leading, spacing: 10) {
            if running {
                ClaudeActivityRow(
                    title: liveActivityTitle(group: group, tools: tools),
                    isRunning: true,
                    action: onOpenActivity
                )
            } else if showsActivity {
                CodeCompletedActivityRow(
                    title: activityTitle(
                        tools: tools,
                        isThinking: group.items.last.map {
                            $0.role == "assistant" && !visibleIDs.contains($0.id) && !$0.thinking.isEmpty
                        } ?? false,
                        running: false,
                        elapsed: elapsed
                    ),
                    action: onOpenActivity
                )
            } else if let elapsed {
                Text("耗时 \(elapsed)")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
            ForEach(group.items) { item in
                if visibleIDs.contains(item.id) {
                    visibleItemBody(item)
                }
            }
        }
    }

    @ViewBuilder
    private func visibleItemBody(_ item: CodeTimelineItem) -> some View {
        if let htmlRender = item.htmlRender {
            CodeHTMLRenderCard(htmlRender: htmlRender)
        } else if let mcpApp = item.mcpApp {
            CodeMcpAppCard(sessionID: sessionID, itemID: item.id, app: mcpApp)
        } else if let homeWidget = item.homeWidget {
            CodeHomeWidgetCard(widget: homeWidget)
        } else if let secret = item.secretRequest {
            CodeSecretRequestCard(itemId: item.id, info: secret) { single, values, decline in
                await store.answerSecretRequest(itemId: item.id, secret: single, values: values, decline: decline)
            }
        } else if let feedback = item.feedbackRequest {
            CodeFeedbackRequestCard(info: feedback) { send, includeConv in
                await store.answerFeedbackRequest(itemId: item.id, send: send, includeConversation: includeConv)
            }
        } else if let link = item.linkRequest {
            CodeLinkRequestCard(info: link) {
                await store.recordLinkRequestDecision(itemId: item.id, info: link, status: "declined")
            }
        } else if let handoff = item.handoffRequest {
            CodeHandoffRequestCard(info: handoff) {
                await store.recordHandoffRequestDecision(itemId: item.id, info: handoff, status: "declined")
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                if let attachments = item.attachments, !attachments.isEmpty {
                    CodeAttachmentRichStrip(
                        store: store,
                        attachments: attachments,
                        alignment: .leading,
                        onPreviewImage: onPreviewImage,
                        onPreviewFileURL: onPreviewFileURL
                    )
                }
                let hasBodyText = !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if hasBodyText {
                    ClaudeMarkdownView(text: item.text, bodySize: bodySize, fileRoot: fileRoot, fontScale: fontScale).equatable()
                }
                if item.isContentOmitted, item.role == "assistant" {
                    Button {
                        ClaudeHaptics.selection()
                        Task { _ = await store.hydrateOmittedTurnItem(itemId: item.id) }
                    } label: {
                        Label("加载完整正文", systemImage: "arrow.down.circle")
                            .font(BoardFont.sans(12.5, weight: .medium))
                            .foregroundStyle(BoardTheme.accent)
                    }
                    .buttonStyle(.plain)
                }
                if let event = item.threadEvent {
                    CodeThreadEventCard(
                        item: item,
                        event: event,
                        onOpenThread: onOpenThread,
                        onImplementPlan: { planId, freshContext in
                            _ = await store.implementPlan(planId: planId, freshContext: freshContext)
                        },
                        onHydrateOmitted: {
                            _ = await store.hydrateOmittedTurnItem(itemId: item.id)
                        }
                    )
                }
                if !running && hasBodyText {
                    assistantActionRow(item)
                }
            }
        }
    }

    private func assistantActionRow(_ item: CodeTimelineItem) -> some View {
        let copied = copiedItemIDInGroup == item.id
        return HStack(spacing: 16) {
            Button {
                onCopy(item)
            } label: {
                HStack(spacing: 4) {
                    ClaudeResponseActionIcon(action: copied ? .checked : .copy)
                    if copied {
                        Text("已复制")
                            .font(BoardFont.sans(12.5))
                    }
                }
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("复制回复")

            Button {
                onSelectText(item.text)
            } label: {
                Image("ClaudeIconMessageSelection")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("选择文本")

            Button {
                onShareText(item.text)
            } label: {
                Image("ClaudeIconMessageForward")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分享回复")

            CodeReadAloudButton(itemID: item.id, text: item.text)

            Spacer(minLength: 4)

            if let timeText = formattedMessageTime(item.timestamp) {
                Text(timeText)
                    .font(BoardFont.mono(11))
                    .foregroundStyle(ClaudePalette.tertiaryInk)
            }
        }
    }

    private static let messageTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private func formattedMessageTime(_ raw: String) -> String? {
        guard let date = T3Mapping.date(raw) else { return nil }
        return Self.messageTimeFormatter.string(from: date)
    }

    private func groupElapsedLabel(for items: [CodeTimelineItem]) -> String? {
        var earliest: Date?
        var latest: Date?
        var fallbackSumMs: Double = 0
        for item in items {
            if let dur = item.durationMs, dur.isFinite, dur > 0 {
                fallbackSumMs += dur
            }
            guard let start = T3Mapping.date(item.timestamp) else { continue }
            if earliest == nil || start < earliest! { earliest = start }
            let end = start.addingTimeInterval(max(0, (item.durationMs ?? 0) / 1000))
            if latest == nil || end > latest! { latest = end }
        }
        let spanSeconds: Double? = if let earliest, let latest, latest > earliest {
            latest.timeIntervalSince(earliest)
        } else if fallbackSumMs > 0 {
            fallbackSumMs / 1000
        } else {
            nil
        }
        guard let spanSeconds, spanSeconds.isFinite, spanSeconds > 0 else { return nil }
        if spanSeconds >= 60 {
            let totalSeconds = Int(spanSeconds.rounded())
            let mins = totalSeconds / 60
            let secs = totalSeconds % 60
            return secs > 0 ? "\(mins) 分 \(secs) 秒" : "\(mins) 分钟"
        }
        return "\(spanSeconds.formatted(.number.precision(.fractionLength(0...1)))) 秒"
    }

    private func liveActivityTitle(group: CodeTimelineGroup, tools: [CodeToolCall]) -> String {
        let stepSuffix = tools.count > 1 ? " · \(tools.count) 步" : ""
        if let activeTool = tools.last(where: { $0.status == "running" }) {
            return "\(toolLine(activeTool))\(stepSuffix)"
        }
        if let lastItem = group.items.last {
            if let tool = lastItem.toolCall {
                return "\(toolLine(tool))\(stepSuffix)"
            }
            let snippetSource = !lastItem.thinking.isEmpty
                ? lastItem.thinking
                : (lastItem.isCommentaryItem ? lastItem.text : "")
            if let headline = latestMeaningfulLine(in: snippetSource) {
                return "\(String(headline.prefix(34)))\(stepSuffix)"
            }
        }
        if let lastTool = tools.last {
            return "\(toolLine(lastTool))\(stepSuffix)"
        }
        return tools.isEmpty ? "思考中…" : "处理中 · \(tools.count) 步"
    }

    private func latestMeaningfulLine(in raw: String) -> String? {
        raw.components(separatedBy: .newlines)
            .map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "*#>-` "))
            }
            .last { !$0.isEmpty }
    }

    private func toolLine(_ tool: CodeToolCall) -> String {
        let verb: String
        switch tool.kind {
        case "read": verb = "读取"
        case "edit": verb = "修改"
        case "write": verb = "写入"
        case "bash": verb = "运行"
        case "search": verb = "检索"
        case "mcp": verb = "调用"
        default: verb = tool.name.isEmpty ? "执行" : tool.name
        }
        let raw = (tool.diff?.path ?? tool.summary).components(separatedBy: .newlines).first ?? ""
        var target = raw.trimmingCharacters(in: .whitespaces)
        if ["read", "edit", "write"].contains(tool.kind) {
            target = target.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? target
        }
        if target.isEmpty || target == tool.name { return verb }
        return verb + " " + String(target.prefix(28))
    }

    private func activityTitle(tools: [CodeToolCall], isThinking: Bool, running: Bool, elapsed: String?) -> String {
        if let elapsed { return "工作了 \(elapsed)\(tools.isEmpty ? "" : " · \(tools.count) 步")" }
        return tools.isEmpty ? "思考过程" : "\(tools.count) 个步骤"
    }
}

/// 独立朗读按钮视图：只在本按钮内部观察全局朗读状态，不破坏 CodeResponseGroupRow 的 Equatable 快路径。
private struct CodeCompletedActivityRow: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button {
            ClaudeHaptics.impact()
            action()
        } label: {
            HStack(spacing: 6) {
                Text(title)
                    .font(BoardFont.sans(13.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(1)
                ClaudeGlyph.chevron.sized(10)
                    .foregroundStyle(ClaudePalette.placeholderInk)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("轻点展开工具与过程详情")
    }
}

private struct CodeReadAloudButton: View {
    let itemID: String
    let text: String

    private var speaker: CodeSpeechSpeaker { CodeSpeechSpeaker.shared }

    var body: some View {
        let isSpeaking = speaker.speakingItemID == itemID
        Button {
            ClaudeHaptics.impact()
            speaker.toggle(itemID: itemID, text: text)
        } label: {
            Image(systemName: isSpeaking ? "stop.circle.fill" : "speaker.wave.2")
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(isSpeaking ? BoardTheme.accent : ClaudePalette.secondaryInk)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isSpeaking ? "停止朗读" : "朗读回复")
    }
}

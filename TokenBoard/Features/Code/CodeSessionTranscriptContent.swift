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

    @Bindable var store: CodeStore
    let sessionID: String
    let isRunning: Bool
    let engineDisplayName: String
    /// 会话项目根，用于把相对路径解析成可点的文件链接。
    let fileRoot: String?
    @Binding var expandedAutomationIDs: Set<String>
    @Binding var copiedItemID: String?
    @Binding var activityID: String?
    @Binding var previewImage: UIImage?
    @Binding var previewFileURL: URL?
    @Binding var selectingText: IdentifiableCodeText?
    @Binding var sharingText: IdentifiableCodeText?
    @Binding var showsScheduledTasks: Bool
    let visibleGroupLimit: Int
    let onLoadOlderHistory: (_ anchorGroupID: String?, _ hasHiddenLocalGroups: Bool) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var groups: [CodeTimelineGroup] { store.timelineGroups }

    var body: some View {
        // 固定使用 VStack + 有界尾部窗口：进页只排版最近一段（不卡），全量真实高度（上滑绝不跳变），不切容器也不触发 iOS 26 LazyVStack 白屏。
        let allGroups = groups
        let hiddenLocalCount = max(0, allGroups.count - visibleGroupLimit)
        let visibleGroups = hiddenLocalCount > 0 ? Array(allGroups.suffix(visibleGroupLimit)) : allGroups
        VStack(alignment: .leading, spacing: 14) {
            transcriptItems(visibleGroups, hiddenLocalCount: hiddenLocalCount)
        }
    }

    @ViewBuilder
    private func transcriptItems(_ currentGroups: [CodeTimelineGroup], hiddenLocalCount: Int) -> some View {
        if let err = store.sessionError {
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

        if hiddenLocalCount > 0 || store.hasMoreHistory || store.isLoadingOlderHistory {
            olderHistoryHeader(anchorGroupID: currentGroups.first?.id, hiddenLocalCount: hiddenLocalCount)
        }

        let waitingForHistory = store.isSessionLoading && currentGroups.isEmpty
        if waitingForHistory {
            HStack(spacing: 10) {
                ProgressView()
                Text("正在载入会话时间线…")
                    .font(BoardFont.sans(14))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        } else if store.timeline.isEmpty {
            emptyConversationHint
        } else {
            conversationRows(currentGroups)
        }

        Color.clear
            .frame(height: 8)
            .id(Self.bottomAnchor)
    }

    private func olderHistoryHeader(anchorGroupID: String?, hiddenLocalCount: Int) -> some View {
        HStack {
            Spacer()
            Button {
                ClaudeHaptics.impact()
                onLoadOlderHistory(anchorGroupID, hiddenLocalCount > 0)
            } label: {
                HStack(spacing: 6) {
                    if store.isLoadingOlderHistory {
                        ProgressView().controlSize(.mini)
                        Text("正在载入更早记录…")
                    } else {
                        ClaudeGlyph.up.sized(11)
                        Text(hiddenLocalCount > 0 ? "展开更早消息（还有 \(hiddenLocalCount) 段）" : "加载更早消息")
                    }
                }
                .font(BoardFont.sans(12.5, weight: .medium))
                .foregroundStyle(ClaudePalette.secondaryInk)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(ClaudePalette.composerPlusFill.opacity(0.85), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(store.isLoadingOlderHistory)
            Spacer()
        }
        .padding(.top, 4)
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
        if let attachments = item.attachments {
            ForEach(Array(attachments.enumerated()), id: \.offset) { _, attachment in
                if attachment.kind == "image", attachment.id != nil {
                    CodeAttachmentThumbnail(store: store, attachment: attachment) { image in
                        previewImage = image
                    }
                } else {
                    Button {
                        guard let id = attachment.id else { return }
                        Task { previewFileURL = await store.attachmentFileURL(id: id, name: attachment.name) }
                    } label: {
                        Label { Text(attachment.name) } icon: { ClaudeGlyph.paperclip.sized(13) }
                            .font(BoardFont.sans(12))
                            .lineLimit(1)
                            .foregroundStyle(ClaudePalette.secondaryInk)
                    }
                    .buttonStyle(.plain)
                    .disabled(attachment.id == nil)
                }
            }
        }
    }

    @ViewBuilder
    private func conversationRows(_ groups: [CodeTimelineGroup]) -> some View {
        ForEach(groups) { group in
            Group {
                if group.isResponse {
                    responseGroup(group, running: isRunning && groups.last?.id == group.id)
                } else if let item = group.items.first {
                    timelineRow(item)
                }
            }
            .id(group.id)
        }
        if isRunning, groups.last?.isResponse != true {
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
                            Text(item.text)
                                .font(BoardFont.sans(16))
                                .foregroundStyle(ClaudePalette.ink)
                                .lineSpacing(4)
                                .textSelection(.enabled)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 11)
                                .background(ClaudePalette.warmSand, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
        case "compaction", "notice":
            HStack(spacing: 8) {
                ClaudeDivider()
                Text(item.text)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                ClaudeDivider()
            }
            .padding(.vertical, 4)
        default:
            EmptyView()
        }
    }

    private func responseGroup(_ group: CodeTimelineGroup, running: Bool) -> some View {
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
        return VStack(alignment: .leading, spacing: 8) {
            if running {
                ClaudeActivityRow(
                    title: liveActivityTitle(group: group, tools: tools),
                    isRunning: true
                ) { activityID = group.id }
            } else if showsActivity {
                ClaudeActivityRow(
                    title: activityTitle(
                        tools: tools,
                        isThinking: group.items.last.map {
                            $0.role == "assistant" && !visibleIDs.contains($0.id) && !$0.thinking.isEmpty
                        } ?? false,
                        running: false,
                        elapsed: elapsed
                    ),
                    isRunning: false
                ) { activityID = group.id }
            } else if let elapsed {
                Text("耗时 \(elapsed)")
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            ForEach(group.items) { item in
                if visibleIDs.contains(item.id) {
                    VStack(alignment: .leading, spacing: 6) {
                        ClaudeMarkdownView(text: item.text, fileRoot: fileRoot).equatable()
                        if !running && !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            assistantActionRow(item)
                        }
                    }
                }
            }
        }
    }

    private func assistantActionRow(_ item: CodeTimelineItem) -> some View {
        let copied = copiedItemID == item.id
        return HStack(spacing: 16) {
            Button {
                UIPasteboard.general.string = item.text
                ClaudeHaptics.impact()
                withAnimation(.snappy) { copiedItemID = item.id }
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    if copiedItemID == item.id {
                        withAnimation(.snappy) { copiedItemID = nil }
                    }
                }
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
                ClaudeHaptics.impact()
                selectingText = IdentifiableCodeText(text: item.text)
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
                ClaudeHaptics.impact()
                sharingText = IdentifiableCodeText(text: item.text)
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
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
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

    private func firstNonEmptyLine(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }
}

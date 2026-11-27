import SwiftUI
import UIKit

struct CodeToolCardView: View {
    private enum CopySection { case command, arguments, output }

    let tool: CodeToolCall
    @State private var expanded = false
    @State private var copyFeedback: (section: CopySection, id: UUID)?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                ClaudeHaptics.impact()
                withAnimation(.snappy(duration: 0.22)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    statusGlyph
                        .frame(width: 18, height: 18)

                    Text(kindLabel)
                        .font(BoardFont.sans(12.5, weight: .semibold))
                        .foregroundStyle(accentTint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(accentTint.opacity(0.11), in: Capsule())

                    Text(displaySummary)
                        .font(BoardFont.mono(12.5))
                        .foregroundStyle(ClaudePalette.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    if let diff = tool.diff {
                        HStack(spacing: 3) {
                            Text("+\(diff.added)")
                                .foregroundStyle(ClaudePalette.statusGreen)
                            Text("-\(diff.removed)")
                                .foregroundStyle(ClaudePalette.destructive)
                        }
                        .font(BoardFont.mono(11.5, weight: .semibold))
                        .monospacedDigit()
                    } else if let ms = tool.durationMs, ms > 0 {
                        Text(ms >= 1000 ? String(format: "%.1fs", ms / 1000) : "\(Int(ms))ms")
                            .font(BoardFont.mono(11))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                            .monospacedDigit()
                    }

                    ClaudeGlyph.chevron.sized(11)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                ClaudeDivider(leading: 14, trailing: 14)
                VStack(alignment: .leading, spacing: 10) {
                    if tool.kind == "bash", let command = fullCommand {
                        HStack {
                            Text("命令")
                                .font(BoardFont.sans(11.5, weight: .medium))
                                .foregroundStyle(ClaudePalette.secondaryInk)
                            Spacer()
                            copyButton(.command, text: command, label: "复制命令")
                        }
                    } else if tool.kind == "bash", !tool.summary.isEmpty, tool.summary != tool.name {
                        copyButton(.command, text: tool.summary, label: "复制命令摘要")
                            .frame(maxWidth: .infinity, alignment: .trailing)
                    }

                    if let args = tool.arguments, tool.diff == nil {
                        let text = formattedArgs(args)
                        if !text.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("参数")
                                        .font(BoardFont.sans(11.5, weight: .medium))
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                    Spacer()
                                    copyButton(.arguments, text: text, label: "复制参数")
                                }
                                Text(text)
                                    .font(BoardFont.mono(12))
                                    .foregroundStyle(ClaudePalette.mutedInk)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }

                    if let diff = tool.diff, !diff.text.isEmpty {
                        CodeInlineDiffBlock(diff: diff, showsFullPath: false)
                    }

                    if !tool.output.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(tool.isError ? "错误输出" : "输出")
                                    .font(BoardFont.sans(11.5, weight: .medium))
                                    .foregroundStyle(tool.isError ? ClaudePalette.destructive : ClaudePalette.secondaryInk)
                                Spacer()
                                copyButton(.output, text: tool.output, label: "复制输出")
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                Text(tool.output)
                                    .font(BoardFont.mono(12))
                                    .foregroundStyle(tool.isError ? ClaudePalette.destructive : ClaudePalette.ink)
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(10)
                            .background(ClaudePalette.composerPlusFill.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                    }
                }
                .padding(14)
            }
        }
        .claudeCard()
        .task(id: copyFeedback?.id) {
            guard let id = copyFeedback?.id else { return }
            do {
                try await Task.sleep(for: .seconds(1.5))
                if copyFeedback?.id == id { copyFeedback = nil }
            } catch { return }
        }
    }

    private var fullCommand: String? {
        for key in ["command", "cmd"] {
            if case .string(let command)? = tool.arguments?[key],
               !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return command
            }
        }
        return nil
    }

    private func copyButton(_ section: CopySection, text: String, label: String) -> some View {
        let copied = copyFeedback?.section == section
        return Button {
            UIPasteboard.general.string = text
            ClaudeHaptics.impact()
            copyFeedback = (section, UUID())
        } label: {
            HStack(spacing: 4) {
                if copied {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .medium))
                } else {
                    ClaudeGlyph.copy.sized(11.5)
                }
                Text(copied ? "已复制" : label)
                    .font(BoardFont.sans(11.5, weight: .medium))
            }
            .foregroundStyle(copied ? BoardTheme.accent : ClaudePalette.secondaryInk)
            .padding(.horizontal, 6)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if tool.status == "running" {
            ProgressView().controlSize(.mini)
        } else if tool.isError || tool.status == "error" {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 14))
                .foregroundStyle(ClaudePalette.destructive)
        } else {
            Image(systemName: toolSymbol)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(accentTint)
        }
    }

    private var toolSymbol: String {
        switch tool.kind {
        case "read": "doc.text"
        case "edit": "pencil.line"
        case "write": "doc.badge.plus"
        case "bash": "terminal"
        case "search": "magnifyingglass"
        case "mcp": "puzzlepiece.extension"
        default: "wrench.and.screwdriver"
        }
    }

    private var kindLabel: String {
        switch tool.kind {
        case "read": "读取"
        case "edit": "修改"
        case "write": "写入"
        case "bash": "命令"
        case "search": "检索"
        case "mcp": "MCP"
        default: tool.name
        }
    }

    private var accentTint: Color {
        if tool.isError || tool.status == "error" { return ClaudePalette.destructive }
        switch tool.kind {
        case "edit", "write": return BoardTheme.accent
        case "bash": return ClaudePalette.adaptive(0x3B72C9, 0x6296E8)
        default: return ClaudePalette.secondaryInk
        }
    }

    private var displaySummary: String {
        switch tool.kind {
        case "read", "edit", "write":
            let path = (tool.diff?.path ?? tool.summary).components(separatedBy: .newlines)[0]
            let parts = path.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            return parts.count > 3 ? "…/" + parts.suffix(3).joined(separator: "/") : path
        default:
            return tool.summary
        }
    }

    private func formattedArgs(_ args: [String: CodeJSONValue]) -> String {
        args.sorted { $0.key < $1.key }
            .filter { $0.key != "oldText" && $0.key != "newText" && $0.key != "content" }
            .map { "\($0.key): \($0.value.displayText)" }
            .joined(separator: "\n")
    }
}

struct CodeInlineDiffBlock: View {
    let diff: CodeToolDiff
    var showsFullPath = true
    var maxLines: Int? = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(showsFullPath ? diff.path : URL(fileURLWithPath: diff.path).lastPathComponent)
                    .font(BoardFont.mono(11.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Text("+\(diff.added)").foregroundStyle(ClaudePalette.statusGreen)
                    Text("-\(diff.removed)").foregroundStyle(ClaudePalette.destructive)
                }
                .font(BoardFont.mono(11.5, weight: .semibold))
                .monospacedDigit()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(ClaudePalette.composerPlusFill.opacity(0.8))

            ClaudeDivider()

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(diff.text.splitlinesLimited(maxLines: maxLines).enumerated()), id: \.offset) { _, line in
                        Text(line.isEmpty ? " " : line)
                            .font(BoardFont.mono(11.5))
                            .foregroundStyle(lineColor(for: line))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(lineBackground(for: line))
                    }
                }
                .padding(.vertical, 6)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(ClaudePalette.border, lineWidth: 0.5)
        }
    }

    private func lineColor(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") {
            return ClaudePalette.secondaryInk
        }
        if line.hasPrefix("+") { return ClaudePalette.statusGreen }
        if line.hasPrefix("-") { return ClaudePalette.destructive }
        return ClaudePalette.ink
    }

    private func lineBackground(for line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return ClaudePalette.statusGreen.opacity(0.11)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return ClaudePalette.destructive.opacity(0.11)
        }
        return .clear
    }
}

private extension String {
    func splitlinesLimited(maxLines: Int?) -> [String] {
        let lines = components(separatedBy: .newlines)
        guard let maxLines, lines.count > maxLines else { return lines }
        return Array(lines.prefix(maxLines)) + ["... (其余 \(lines.count - maxLines) 行请在右上角「变更」抽屉查看)"]
    }
}

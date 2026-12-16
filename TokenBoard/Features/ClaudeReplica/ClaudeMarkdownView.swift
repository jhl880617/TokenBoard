import SwiftUI
import UIKit

/// Claude 原生风格 Markdown 渲染器：支持标题、段落、行内格式、列表、引用、分割线、表格与 #1E1E1E 深色代码块。
struct ClaudeMarkdownView: View, Equatable {
    let text: String
    var bodySize: CGFloat = ClaudeChatTypography.bodySize
    /// 会话项目根目录：相对路径（`TokenBoard/App/App.swift:12`）靠它解析成绝对路径。
    var fileRoot: String? = nil
    /// 全局字号档位令牌：参与 Equatable 比较，切换字号时确保视图立即重绘。
    var fontScale: String = ClaudeConversationFontSize.current.rawValue

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.bodySize == rhs.bodySize && lhs.fileRoot == rhs.fileRoot && lhs.fontScale == rhs.fontScale
    }

    /// 后台预热路径链接、Markdown 分块、行内富文本与代码高亮缓存，避免进页首帧卡在主线程。
    nonisolated static func prewarm(texts: [String], fileRoot: String?, bodySize: CGFloat = ClaudeChatTypography.bodySize) {
        for raw in texts where !raw.isEmpty {
            let linked = ClaudePathLinker.link(raw, root: fileRoot)
            let blocks = ClaudeMarkdownParser.parseCached(linked)
            for block in blocks {
                switch block {
                case .paragraph(let s):
                    ClaudeInlineMarkdown.prewarm(s, baseSize: bodySize)
                case .heading(let level, let s):
                    let size = headingSize(level, bodySize: bodySize)
                    ClaudeInlineMarkdown.prewarm(s, baseSize: size, defaultWeight: .semibold)
                case .bullet(let items), .numbered(let items):
                    for item in items {
                        ClaudeInlineMarkdown.prewarm(item, baseSize: bodySize)
                    }
                case .quote(let s):
                    ClaudeInlineMarkdown.prewarm(s, baseSize: max(13.5, bodySize - 1))
                case .rule:
                    break
                case .code(let lang, let code):
                    _ = ClaudeCodeHighlighter.highlightCached(code, language: lang)
                case .table(let header, _, let rows):
                    for cell in header {
                        ClaudeInlineMarkdown.prewarm(cell, baseSize: 13, defaultWeight: .semibold)
                    }
                    for row in rows {
                        for cell in row {
                            ClaudeInlineMarkdown.prewarm(cell, baseSize: 14)
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            ForEach(Array(ClaudeMarkdownParser.parseCached(ClaudePathLinker.link(text, root: fileRoot)).enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func blockView(_ block: ClaudeMDBlock) -> some View {
        switch block {
        case .paragraph(let s):
            ClaudeInlineMarkdown.text(s, baseSize: bodySize)
                .foregroundStyle(ClaudePalette.ink)
                .lineSpacing(3)
                .textSelection(.enabled)

        case .heading(let level, let s):
            ClaudeInlineMarkdown.text(s, baseSize: Self.headingSize(level, bodySize: bodySize), defaultWeight: .semibold)
                .foregroundStyle(ClaudePalette.ink)
                .padding(.top, level <= 2 ? 6 : 2)
                .textSelection(.enabled)

        case .bullet(let items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                            .font(BoardFont.font(bodySize, weight: .semibold))
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        ClaudeInlineMarkdown.text(item, baseSize: bodySize)
                            .foregroundStyle(ClaudePalette.ink)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                    }
                }
            }

        case .numbered(let items):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(index + 1).")
                            .font(BoardFont.font(max(13.5, bodySize - 1.5), weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(ClaudePalette.secondaryInk)
                        ClaudeInlineMarkdown.text(item, baseSize: bodySize)
                            .foregroundStyle(ClaudePalette.ink)
                            .lineSpacing(2)
                            .textSelection(.enabled)
                    }
                }
            }

        case .quote(let s):
            ClaudeInlineMarkdown.text(s, baseSize: max(13.5, bodySize - 1))
                .foregroundStyle(ClaudePalette.mutedInk)
                .lineSpacing(2)
                .padding(.vertical, 3)
                .padding(.leading, 14)
                .overlay(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(ClaudePalette.border)
                        .frame(width: 3)
                }
                .textSelection(.enabled)

        case .rule:
            Rectangle()
                .fill(ClaudePalette.border)
                .frame(height: 1)
                .padding(.vertical, 4)

        case .code(let lang, let code):
            ClaudeCodeBlockCard(language: lang, code: code)

        case .table(let header, let aligns, let rows):
            ClaudeTableBlock(header: header, aligns: aligns, rows: rows).equatable()
        }
    }

    nonisolated static func headingSize(_ level: Int, bodySize: CGFloat) -> CGFloat {
        switch level {
        case 1: return bodySize + 4
        case 2: return bodySize + 2
        case 3: return bodySize + 1
        default: return bodySize
        }
    }
}

private final class ClaudeCachedAttributedText: NSObject {
    let value: AttributedString
    init(_ value: AttributedString) { self.value = value }
}

private enum ClaudeInlineMarkdown {
    nonisolated(unsafe) private static let cache: NSCache<NSString, ClaudeCachedAttributedText> = {
        let cache = NSCache<NSString, ClaudeCachedAttributedText>()
        cache.countLimit = 512
        return cache
    }()

    nonisolated static func prewarm(_ s: String, baseSize: CGFloat = ClaudeChatTypography.bodySize, defaultWeight: UIFont.Weight = .regular) {
        _ = attributed(s, baseSize: baseSize, defaultWeight: defaultWeight)
    }

    nonisolated private static func attributed(_ s: String, baseSize: CGFloat, defaultWeight: UIFont.Weight) -> AttributedString? {
        let fontScale = ClaudeConversationFontSize.current.rawValue
        let key: NSString? = s.utf16.count <= 4000
            ? "\(fontScale)|\(Int((baseSize * 10).rounded()))|\(defaultWeight.rawValue)|\(s)" as NSString
            : nil
        if let key, let cached = cache.object(forKey: key) {
            return cached.value
        }
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var attr = try? AttributedString(markdown: ClaudeMarkdownBold.fixCjkBold(s), options: options) {
            for run in attr.runs {
                let intents = run.inlinePresentationIntent ?? []
                if intents.contains(.code) {
                    attr[run.range].font = BoardFont.mono(max(12.5, baseSize - 2.5), weight: defaultWeight == .semibold ? .semibold : .regular)
                } else if intents.contains(.stronglyEmphasized) {
                    attr[run.range].font = BoardFont.font(baseSize, weight: .semibold)
                } else {
                    attr[run.range].font = BoardFont.font(baseSize, weight: defaultWeight)
                }
            }
            if let key {
                cache.setObject(ClaudeCachedAttributedText(attr), forKey: key)
            }
            return attr
        }
        return nil
    }

    static func text(_ s: String, baseSize: CGFloat = ClaudeChatTypography.bodySize, defaultWeight: UIFont.Weight = .regular) -> Text {
        if let attr = attributed(s, baseSize: baseSize, defaultWeight: defaultWeight) {
            return Text(attr)
        }
        return Text(s).font(BoardFont.font(baseSize, weight: defaultWeight))
    }
}

private struct ClaudeCodeBlockCard: View {
    let language: String
    let code: String
    @State private var copied = false
    @State private var isExpanded = false
    @State private var wrapLines = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let headerInk = ClaudePalette.adaptive(0x625F58, 0xB8B5AD)
    private static let collapseLineThreshold = 24
    private static let collapsedMaxHeight: CGFloat = 380

    private var lineCount: Int {
        guard !code.isEmpty else { return 0 }
        var count = 1
        let trimmedEnd = code.hasSuffix("\n") ? code.dropLast() : Substring(code)
        for ch in trimmedEnd where ch == "\n" {
            count += 1
        }
        return count
    }

    private var isCollapsible: Bool {
        lineCount > Self.collapseLineThreshold
    }

    private var isCollapsed: Bool {
        isCollapsible && !isExpanded
    }

    private var highlightedCodeText: some View {
        Text(ClaudeCodeHighlighter.highlightCached(code, language: language))
            .font(BoardFont.mono(13.5))
            .lineSpacing(3.5)
            .textSelection(.enabled)
            .padding(12)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text(language.isEmpty ? "code" : language.lowercased())
                        .font(BoardFont.mono(12, weight: .medium))
                        .foregroundStyle(Self.headerInk)
                    if lineCount > 1 {
                        Text("· \(lineCount) 行")
                            .font(BoardFont.mono(11))
                            .foregroundStyle(Self.headerInk.opacity(0.72))
                    }
                }
                .lineLimit(1)
                Spacer()
                Button {
                    ClaudeHaptics.impact()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                        wrapLines.toggle()
                    }
                } label: {
                    Text(wrapLines ? "已换行" : "换行")
                        .font(BoardFont.sans(11.5, weight: .medium))
                        .foregroundStyle(wrapLines ? ClaudePalette.ink : Self.headerInk)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3.5)
                        .background(
                            wrapLines ? ClaudePalette.surface.opacity(0.85) : Color.clear,
                            in: Capsule()
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(wrapLines ? "切换为横向滚动" : "切换为自动换行")

                Button {
                    UIPasteboard.general.string = code
                    ClaudeHaptics.impact()
                    withAnimation(.snappy) { copied = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(.snappy) { copied = false }
                    }
                } label: {
                    HStack(spacing: 4) {
                        ClaudeResponseActionIcon(action: copied ? .checked : .copy, size: 13)
                        Text(copied ? "已复制" : "复制")
                            .font(BoardFont.sans(12, weight: .medium))
                    }
                    .foregroundStyle(copied ? ClaudePalette.ink : Self.headerInk)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .padding(.leading, 12)
            .padding(.trailing, 8)
            .padding(.vertical, 6)
            .background(ClaudePalette.codeHeader)

            Group {
                if wrapLines {
                    highlightedCodeText
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        highlightedCodeText
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
            }
            .frame(maxHeight: isCollapsed ? Self.collapsedMaxHeight : nil, alignment: .topLeading)
            .clipped()
            .overlay(alignment: .bottom) {
                if isCollapsed {
                    LinearGradient(
                        colors: [
                            ClaudePalette.codeBackground.opacity(0),
                            ClaudePalette.codeBackground
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 44)
                    .allowsHitTesting(false)
                }
            }

            if isCollapsible {
                Rectangle()
                    .fill(ClaudePalette.border.opacity(0.35))
                    .frame(height: 0.5)
                Button {
                    ClaudeHaptics.impact()
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                        isExpanded.toggle()
                    }
                } label: {
                    Text(isExpanded ? "收起代码" : "展开全部 \(lineCount) 行")
                        .font(BoardFont.sans(12, weight: .medium))
                        .foregroundStyle(Self.headerInk)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(ClaudePalette.codeHeader)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(ClaudePalette.codeBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct ClaudeTableBlock: View, Equatable {
    let header: [String]
    let aligns: [ClaudeTableAlign]
    let rows: [[String]]
    private let columns: Int
    private let columnMaxUnits: [CGFloat]
    @State private var availableWidth: CGFloat = 384

    init(header: [String], aligns: [ClaudeTableAlign], rows: [[String]]) {
        self.header = header
        self.aligns = aligns
        self.rows = rows
        let colCount = max(header.count, rows.map(\.count).max() ?? 0)
        self.columns = colCount
        self.columnMaxUnits = (0..<colCount).map { col in
            var maxUnits: CGFloat = 0
            if col < header.count {
                maxUnits = max(maxUnits, Self.visualUnits(header[col]))
            }
            for row in rows where col < row.count {
                maxUnits = max(maxUnits, Self.visualUnits(row[col]))
            }
            return maxUnits
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.header == rhs.header && lhs.aligns == rhs.aligns && lhs.rows == rhs.rows
    }

    private func columnWidths(for containerWidth: CGFloat) -> [CGFloat] {
        guard columns > 0 else { return [] }
        let minColumnWidth: CGFloat = 60
        let maxColumnWidth: CGFloat = columns == 2
            ? min(270, max(210, floor(containerWidth * 0.66)))
            : 215
        var widths = columnMaxUnits.map { maxUnits -> CGFloat in
            let natural = ceil(maxUnits * 14.0) + 24
            return min(maxColumnWidth, max(minColumnWidth, natural))
        }
        let total = widths.reduce(0, +)
        if total < containerWidth, total > 0 {
            let extra = containerWidth - total
            for i in widths.indices {
                widths[i] += floor(extra * (widths[i] / total))
            }
            let remainder = containerWidth - widths.reduce(0, +)
            if let last = widths.indices.last {
                widths[last] += remainder
            }
        }
        return widths
    }

    var body: some View {
        let widths = columnWidths(for: availableWidth)
        let totalWidth = widths.reduce(0, +)
        ScrollView(.horizontal, showsIndicators: totalWidth > availableWidth + 2) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<columns, id: \.self) { c in
                        cell(c < header.count ? header[c] : "", column: c, width: widths[c], isHeader: true)
                    }
                }
                .frame(width: totalWidth, alignment: .leading)
                .background(ClaudePalette.warmSand.opacity(0.6))

                Rectangle()
                    .fill(ClaudePalette.border)
                    .frame(width: totalWidth, height: 1)

                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 {
                        Rectangle()
                            .fill(ClaudePalette.border.opacity(0.6))
                            .frame(width: totalWidth, height: 0.5)
                    }
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<columns, id: \.self) { c in
                            cell(c < row.count ? row[c] : "", column: c, width: widths[c], isHeader: false)
                        }
                    }
                    .frame(width: totalWidth, alignment: .leading)
                    .background(ClaudePalette.surface)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .background(ClaudePalette.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ClaudePalette.border, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0, abs(width - availableWidth) > 1 {
                availableWidth = width
            }
        }
    }

    private func cell(_ s: String, column: Int, width: CGFloat, isHeader: Bool) -> some View {
        let align = column < aligns.count ? aligns[column] : .leading
        return ClaudeInlineMarkdown.text(s, baseSize: isHeader ? 13 : 14, defaultWeight: isHeader ? .semibold : .regular)
            .foregroundStyle(isHeader ? ClaudePalette.secondaryInk : ClaudePalette.ink)
            .lineSpacing(isHeader ? 2 : 3)
            .multilineTextAlignment(align.textAlignment)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, isHeader ? 8 : 9)
            .frame(width: width, alignment: align.frameAlignment)
    }

    private static func visualUnits(_ raw: String) -> CGFloat {
        // 去除行内 Markdown 链接 URL 与强调标记后估算单行宽度，避免链接列被撑宽。
        var visible = ""
        var index = raw.startIndex
        while index < raw.endIndex {
            if raw[index] == "[",
               let closeBracket = raw[raw.index(after: index)...].firstIndex(of: "]") {
                let afterBracket = raw.index(after: closeBracket)
                if afterBracket < raw.endIndex, raw[afterBracket] == "(",
                   let closeParen = raw[raw.index(after: afterBracket)...].firstIndex(of: ")") {
                    visible.append(contentsOf: raw[raw.index(after: index)..<closeBracket])
                    index = raw.index(after: closeParen)
                    continue
                }
            }
            visible.append(raw[index])
            index = raw.index(after: index)
        }
        let stripped = visible
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        var units: CGFloat = 0
        for scalar in stripped.unicodeScalars {
            if scalar.value < 0x80 {
                units += 0.56
            } else {
                units += 1.0
            }
        }
        return units
    }
}

private enum ClaudeTableAlign {
    case leading, center, trailing

    var frameAlignment: Alignment {
        switch self {
        case .leading: return .topLeading
        case .center: return .top
        case .trailing: return .topTrailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

private enum ClaudeMDBlock {
    case paragraph(String)
    case heading(Int, String)
    case bullet([String])
    case numbered([String])
    case quote(String)
    case rule
    case code(String, String)
    case table([String], [ClaudeTableAlign], [[String]])
}

private enum ClaudeMarkdownParser {
    private final class CachedBlocks: NSObject {
        let blocks: [ClaudeMDBlock]
        init(_ blocks: [ClaudeMDBlock]) { self.blocks = blocks }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, CachedBlocks> = {
        let c = NSCache<NSString, CachedBlocks>()
        c.countLimit = 240
        return c
    }()

    nonisolated static func parseCached(_ text: String) -> [ClaudeMDBlock] {
        let key = text as NSString
        if let hit = cache.object(forKey: key) {
            return hit.blocks
        }
        let parsed = parse(text)
        cache.setObject(CachedBlocks(parsed), forKey: key)
        return parsed
    }

    static func parse(_ text: String) -> [ClaudeMDBlock] {
        var blocks: [ClaudeMDBlock] = []
        var para: [String] = []
        var bullets: [String] = []
        var numbers: [String] = []
        var quote: [String] = []
        var table: [String] = []
        var codeFence: String?
        var codeLang = ""
        var codeLines: [String] = []

        func flush() {
            if !para.isEmpty {
                blocks.append(.paragraph(para.joined(separator: "\n")))
                para = []
            }
            if !bullets.isEmpty {
                blocks.append(.bullet(bullets))
                bullets = []
            }
            if !numbers.isEmpty {
                blocks.append(.numbered(numbers))
                numbers = []
            }
            if !quote.isEmpty {
                blocks.append(.quote(quote.joined(separator: "\n")))
                quote = []
            }
            if !table.isEmpty {
                let cells = table.map { splitRow($0) }
                if cells.count >= 2, isSeparator(table[1]) {
                    blocks.append(.table(cells[0], cells[1].map { alignment($0) }, Array(cells.dropFirst(2))))
                } else {
                    blocks.append(.paragraph(table.joined(separator: "\n")))
                }
                table = []
            }
        }

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let fence = codeFence {
                let closing = trimmed.prefix { $0 == fence.first }
                if closing.count >= fence.count && trimmed.dropFirst(closing.count).isEmpty {
                    blocks.append(.code(codeLang, codeLines.joined(separator: "\n")))
                    codeFence = nil
                    codeLines = []
                } else {
                    codeLines.append(line)
                }
                continue
            }

            if let marker = trimmed.first, marker == "`" || marker == "~" {
                let opening = trimmed.prefix { $0 == marker }
                let language = trimmed.dropFirst(opening.count)
                if opening.count >= 3 && (marker == "~" || !language.contains("`")) {
                    flush()
                    codeFence = String(opening)
                    codeLang = language.trimmingCharacters(in: .whitespaces)
                    continue
                }
            }

            if trimmed.hasPrefix("|") {
                if !para.isEmpty || !bullets.isEmpty || !numbers.isEmpty || !quote.isEmpty { flush() }
                table.append(trimmed)
                continue
            }
            if !table.isEmpty { flush() }

            if trimmed.isEmpty {
                flush()
                continue
            }
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flush()
                blocks.append(.rule)
                continue
            }
            if let h = heading(trimmed) {
                flush()
                blocks.append(.heading(h.0, h.1))
                continue
            }
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                if !para.isEmpty || !numbers.isEmpty || !quote.isEmpty { flush() }
                bullets.append(String(trimmed.dropFirst(2)))
                continue
            }
            if let item = numberedItem(trimmed) {
                if !bullets.isEmpty || !para.isEmpty || !quote.isEmpty { flush() }
                numbers.append(item)
                continue
            }
            if trimmed.hasPrefix(">") {
                if !bullets.isEmpty || !para.isEmpty || !numbers.isEmpty { flush() }
                quote.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
                continue
            }
            if !bullets.isEmpty || !numbers.isEmpty || !quote.isEmpty { flush() }
            para.append(line)
        }

        if codeFence != nil {
            blocks.append(.code(codeLang, codeLines.joined(separator: "\n")))
        }
        flush()
        return blocks
    }

    private static func heading(_ s: String) -> (Int, String)? {
        for level in (1...6).reversed() {
            let prefix = String(repeating: "#", count: level) + " "
            if s.hasPrefix(prefix) {
                return (level, String(s.dropFirst(prefix.count)))
            }
        }
        return nil
    }

    private static func numberedItem(_ s: String) -> String? {
        guard let dot = s.firstIndex(of: "."), dot > s.startIndex,
              s[s.startIndex..<dot].allSatisfy(\.isNumber),
              s.index(after: dot) < s.endIndex,
              s[s.index(after: dot)] == " " else {
            return nil
        }
        return String(s[s.index(dot, offsetBy: 2)...])
    }

    private static func splitRow(_ line: String) -> [String] {
        var t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") && !t.hasSuffix("\\|") { t.removeLast() }
        return t.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func isSeparator(_ line: String) -> Bool {
        line.contains("-") && line.allSatisfy { "|-: ".contains($0) }
    }

    private static func alignment(_ cell: String) -> ClaudeTableAlign {
        let left = cell.hasPrefix(":")
        let right = cell.hasSuffix(":")
        if left && right { return .center }
        if right { return .trailing }
        return .leading
    }
}

private enum ClaudeCodeHighlighter {
    private static let plain = ClaudePalette.adaptive(0x252421, 0xE8E3DA)
    private static let keyword = ClaudePalette.adaptive(0x70358B, 0xC9A0DC)
    private static let string = ClaudePalette.adaptive(0x416724, 0xABCB8F)
    private static let comment = ClaudePalette.adaptive(0x635D53, 0x8C867C)
    private static let number = ClaudePalette.adaptive(0x8A4B21, 0xE8A86E)
    private static let type = ClaudePalette.adaptive(0x1C6071, 0x80C2D6)

    private static let hashLangs: Set<String> = [
        "python", "py", "ruby", "rb", "sh", "bash", "zsh", "shell", "yaml", "yml", "toml", "dockerfile"
    ]

    private static let keywords: Set<String> = [
        "let", "var", "func", "def", "class", "struct", "enum", "protocol", "extension", "return",
        "if", "else", "elif", "for", "while", "in", "switch", "case", "default", "break", "continue",
        "import", "from", "export", "as", "try", "catch", "throw", "throws", "async", "await", "guard",
        "self", "Self", "nil", "null", "None", "true", "false", "True", "False", "public", "private",
        "internal", "static", "final", "override", "const", "fn", "pub", "impl", "actor", "some", "any"
    ]

    private final class HighlightBox: NSObject {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    nonisolated(unsafe) private static let highlightCache: NSCache<NSString, HighlightBox> = {
        let c = NSCache<NSString, HighlightBox>()
        c.countLimit = 260
        return c
    }()

    private static let plainUI = UIColor(plain)
    private static let keywordUI = UIColor(keyword)
    private static let stringUI = UIColor(string)
    private static let commentUI = UIColor(comment)
    private static let numberUI = UIColor(number)
    private static let typeUI = UIColor(type)

    /// 超长代码块跳过逐字高亮，避免主线程卡顿。
    private static let maxHighlightUTF16Length = 12_000

    nonisolated static func highlightCached(_ code: String, language: String) -> AttributedString {
        if code.utf16.count > maxHighlightUTF16Length {
            var plainAttr = AttributedString(code)
            plainAttr.foregroundColor = plain
            return plainAttr
        }
        let key = "\(language.lowercased())\u{0}\(code)" as NSString
        if let hit = highlightCache.object(forKey: key) {
            return hit.value
        }
        let built = highlight(code, language: language)
        highlightCache.setObject(HighlightBox(built), forKey: key)
        return built
    }

    static func highlight(_ code: String, language: String) -> AttributedString {
        if code.utf16.count > maxHighlightUTF16Length {
            var plainAttr = AttributedString(code)
            plainAttr.foregroundColor = plain
            return plainAttr
        }
        let lang = language.lowercased()
        let usesHash = hashLangs.contains(lang)
        let nsCode = code as NSString
        let length = nsCode.length
        let mutable = NSMutableAttributedString(string: code, attributes: [.foregroundColor: plainUI])
        var i = 0

        @inline(__always) func charAt(_ idx: Int) -> unichar { nsCode.character(at: idx) }
        @inline(__always) func isDigit(_ c: unichar) -> Bool { c >= 0x30 && c <= 0x39 }
        @inline(__always) func isUpper(_ c: unichar) -> Bool { c >= 0x41 && c <= 0x5A }
        @inline(__always) func isLetter(_ c: unichar) -> Bool {
            (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A)
        }
        @inline(__always) func isIdent(_ c: unichar) -> Bool {
            isLetter(c) || isDigit(c) || c == 0x5F
        }
        @inline(__always) func endOfLine(_ k: Int) -> Int {
            var e = k
            while e < length && charAt(e) != 0x0A { e += 1 }
            return e
        }
        @inline(__always) func paint(_ from: Int, _ to: Int, _ color: UIColor) {
            guard to > from else { return }
            mutable.addAttribute(.foregroundColor, value: color, range: NSRange(location: from, length: to - from))
        }

        while i < length {
            let c = charAt(i)

            if usesHash && c == 0x23 { // #
                let end = endOfLine(i)
                paint(i, end, commentUI)
                i = end
                continue
            }
            if !usesHash && c == 0x2F && i + 1 < length && charAt(i + 1) == 0x2F { // //
                let end = endOfLine(i)
                paint(i, end, commentUI)
                i = end
                continue
            }
            if !usesHash && c == 0x2F && i + 1 < length && charAt(i + 1) == 0x2A { // /*
                var end = i + 2
                while end + 1 < length && !(charAt(end) == 0x2A && charAt(end + 1) == 0x2F) {
                    end += 1
                }
                end = min(length, end + 2)
                paint(i, end, commentUI)
                i = end
                continue
            }
            if c == 0x22 || c == 0x27 { // " or '
                let quote = c
                var end = i + 1
                while end < length {
                    let ch = charAt(end)
                    if ch == 0x5C && end + 1 < length {
                        end += 2
                        continue
                    }
                    if ch == quote || ch == 0x0A {
                        end += 1
                        break
                    }
                    end += 1
                }
                paint(i, end, stringUI)
                i = end
                continue
            }
            if isDigit(c) && (i == 0 || !isLetter(charAt(i - 1))) {
                var end = i + 1
                while end < length {
                    let ch = charAt(end)
                    if isDigit(ch) || ch == 0x2E || ch == 0x5F { end += 1 } else { break }
                }
                paint(i, end, numberUI)
                i = end
                continue
            }
            if isLetter(c) || c == 0x5F || c == 0x40 { // letter, _, @
                var end = i + 1
                while end < length && isIdent(charAt(end)) { end += 1 }
                if c == 0x40 {
                    paint(i, end, keywordUI)
                } else {
                    let word = nsCode.substring(with: NSRange(location: i, length: end - i))
                    if keywords.contains(word) {
                        paint(i, end, keywordUI)
                    } else if isUpper(c) {
                        paint(i, end, typeUI)
                    }
                }
                i = end
                continue
            }
            i += 1
        }
        return AttributedString(mutable)
    }
}

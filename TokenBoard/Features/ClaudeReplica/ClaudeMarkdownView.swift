import AVKit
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
                case .media:
                    break
                case .details(let summary, let inner, _):
                    ClaudeInlineMarkdown.prewarm(summary, baseSize: bodySize, defaultWeight: .semibold)
                    prewarm(texts: [inner], fileRoot: fileRoot, bodySize: bodySize)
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
        .tint(ClaudePalette.linkInk)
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

        case .media(let alt, let source):
            ClaudeInlineMediaCard(alt: alt, source: source, fileRoot: fileRoot)

        case .details(let summary, let inner, let initiallyOpen):
            ClaudeDetailsBlockCard(
                summary: summary,
                bodyMarkdown: inner,
                initiallyOpen: initiallyOpen,
                bodySize: bodySize,
                fileRoot: fileRoot,
                fontScale: fontScale
            )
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
                if run.link != nil {
                    attr[run.range].foregroundColor = ClaudePalette.linkInk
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
                    ClaudeHaptics.soft()
                    withAnimation(ClaudeMotion.resolve(ClaudeMotion.snappy, reduceMotion: reduceMotion)) {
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
                .buttonStyle(.claudePress)
                .accessibilityLabel(wrapLines ? "切换为横向滚动" : "切换为自动换行")

                Button {
                    UIPasteboard.general.string = code
                    ClaudeHaptics.soft()
                    withAnimation(ClaudeMotion.quick) { copied = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(ClaudeMotion.quick) { copied = false }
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
                .buttonStyle(.claudePress)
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
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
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
                    withAnimation(reduceMotion ? nil : ClaudeMotion.snappy) {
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
    @State private var availableWidth: CGFloat = 358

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
    case media(alt: String, source: String)
    case details(summary: String, body: String, initiallyOpen: Bool)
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
        var detailsDepth = 0
        var detailsInitiallyOpen = false
        var detailsSummary = ""
        var detailsLines: [String] = []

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
                    let blockText = codeLines.joined(separator: "\n")
                    if detailsDepth > 0 {
                        detailsLines.append("\(fence)\(codeLang)\n\(blockText)\n\(fence)")
                    } else {
                        blocks.append(.code(codeLang, blockText))
                    }
                    codeFence = nil
                    codeLines = []
                } else {
                    codeLines.append(line)
                }
                continue
            }

            if detailsDepth > 0 {
                let lower = trimmed.lowercased()
                if lower.hasPrefix("<details") {
                    detailsDepth += 1
                    detailsLines.append(line)
                    continue
                }
                if lower.contains("</details>") {
                    detailsDepth -= 1
                    if detailsDepth == 0 {
                        let beforeClose = line.replacingOccurrences(
                            of: "</details>",
                            with: "",
                            options: .caseInsensitive
                        ).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !beforeClose.isEmpty { detailsLines.append(beforeClose) }
                        let summaryText = detailsSummary.isEmpty ? "展开详情" : detailsSummary
                        blocks.append(.details(
                            summary: summaryText,
                            body: detailsLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                            initiallyOpen: detailsInitiallyOpen
                        ))
                        detailsSummary = ""
                        detailsLines = []
                        detailsInitiallyOpen = false
                    } else {
                        detailsLines.append(line)
                    }
                    continue
                }
                if detailsSummary.isEmpty, let summary = extractSummary(trimmed) {
                    detailsSummary = summary
                    continue
                }
                detailsLines.append(line)
                continue
            }

            let lowerTrimmed = trimmed.lowercased()
            if lowerTrimmed.hasPrefix("<details") && lowerTrimmed.contains(">") {
                flush()
                detailsInitiallyOpen = lowerTrimmed.contains(" open") || lowerTrimmed.contains("open>")
                detailsSummary = extractSummary(trimmed) ?? ""
                if lowerTrimmed.contains("</details>") {
                    let cleaned = stripDetailsWrapper(trimmed)
                    blocks.append(.details(
                        summary: detailsSummary.isEmpty ? "展开详情" : detailsSummary,
                        body: cleaned,
                        initiallyOpen: detailsInitiallyOpen
                    ))
                    detailsSummary = ""
                    detailsInitiallyOpen = false
                } else {
                    detailsDepth = 1
                    detailsLines = []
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
            if let media = standaloneMedia(trimmed) {
                flush()
                blocks.append(.media(alt: media.alt, source: media.source))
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
        if detailsDepth > 0 {
            let summaryText = detailsSummary.isEmpty ? "展开详情" : detailsSummary
            blocks.append(.details(
                summary: summaryText,
                body: detailsLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines),
                initiallyOpen: detailsInitiallyOpen
            ))
        }
        flush()
        return blocks
    }

    private static let standaloneMediaPattern = try! NSRegularExpression(
        pattern: #"^!\[([^\]\n]*)\]\(([^)\n]+)\)$"#
    )

    private static func standaloneMedia(_ line: String) -> (alt: String, source: String)? {
        guard line.hasPrefix("![") && line.hasSuffix(")") else { return nil }
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = standaloneMediaPattern.firstMatch(in: line, range: range),
              match.range.location == 0, match.range.length == ns.length else { return nil }
        let alt = ns.substring(with: match.range(at: 1))
        var target = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
        if target.hasPrefix("<"), target.hasSuffix(">"), target.count >= 2 {
            target = String(target.dropFirst().dropLast())
        }
        guard !target.isEmpty else { return nil }
        return (alt, target)
    }

    private static func extractSummary(_ text: String) -> String? {
        let lower = text.lowercased()
        guard let start = lower.range(of: "<summary"),
              let openEnd = lower.range(of: ">", range: start.upperBound..<lower.endIndex),
              let close = lower.range(of: "</summary>", range: openEnd.upperBound..<lower.endIndex) else {
            return nil
        }
        let sIdx = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: openEnd.upperBound))
        let eIdx = text.index(text.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: close.lowerBound))
        return String(text[sIdx..<eIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripDetailsWrapper(_ text: String) -> String {
        var out = text
        if let regex = try? NSRegularExpression(pattern: #"<details[^>]*>|<summary[^>]*>.*?</summary>|</details>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let range = NSRange(out.startIndex..., in: out)
            out = regex.stringByReplacingMatches(in: out, range: range, withTemplate: "")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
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

// MARK: - Markdown 内联媒体块（图片 / 音视频，支持本地路径、网络链接与 t3-context://v1/image）

private final class ClaudeInlineMediaImageCache: @unchecked Sendable {
    static let shared = ClaudeInlineMediaImageCache()
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 120
        c.totalCostLimit = 160 * 1024 * 1024
        return c
    }()
    private let sizeLock = NSLock()
    private var aspectRatios: [String: CGFloat] = [:]

    func cachedAspectRatio(forKey key: String) -> CGFloat? {
        sizeLock.lock()
        defer { sizeLock.unlock() }
        return aspectRatios[key]
    }

    func rememberSize(_ size: CGSize, forKey key: String) {
        guard size.width > 1, size.height > 1 else { return }
        let ratio = size.width / size.height
        sizeLock.lock()
        if aspectRatios.count > 400 { aspectRatios.removeAll(keepingCapacity: true) }
        aspectRatios[key] = ratio
        sizeLock.unlock()
    }

    func image(forKey key: String) -> UIImage? {
        if let hit = cache.object(forKey: key as NSString) {
            rememberSize(hit.size, forKey: key)
            return hit
        }
        if let data = MediaDiskCache.shared.loadData(forKey: "inline-preview:\(key)")
            ?? MediaDiskCache.shared.loadData(forKey: "inline:\(key)"),
           let decoded = UIImage(data: data) {
            storeMemory(decoded, forKey: key)
            return decoded
        }
        return nil
    }

    func memoryImage(forKey key: String) -> UIImage? {
        if let hit = cache.object(forKey: key as NSString) {
            rememberSize(hit.size, forKey: key)
            return hit
        }
        return nil
    }

    func store(_ image: UIImage, forKey key: String) {
        storeMemory(image, forKey: key)
    }

    /// 仅落盘压缩预览图（最长边 1080px），点开全屏时再按需加载原图。
    func storeCompressedPreview(rawData: Data, forKey key: String) async -> UIImage? {
        let result = await Task.detached(priority: .userInitiated) {
            MediaDiskCache.compressedImageData(from: rawData, maxPixelSize: 1080, jpegQuality: 0.78)
        }.value
        guard let result else { return nil }
        storeMemory(result.image, forKey: key)
        MediaDiskCache.shared.saveData(result.data, forKey: "inline-preview:\(key)")
        return result.image
    }

    func fullImageData(forKey key: String) -> Data? {
        MediaDiskCache.shared.loadData(forKey: "inline-full:\(key)")
    }

    func saveFullImageData(_ data: Data, forKey key: String) {
        MediaDiskCache.shared.saveData(data, forKey: "inline-full:\(key)")
    }

    private func storeMemory(_ image: UIImage, forKey key: String) {
        rememberSize(image.size, forKey: key)
        let cost = Int(image.size.width * image.size.height * image.scale * image.scale * 4)
        cache.setObject(image, forKey: key as NSString, cost: max(cost, 1))
    }
}

private struct ClaudeInlineMediaCard: View {
    let alt: String
    let source: String
    let fileRoot: String?

    @State private var image: UIImage?
    @State private var mediaFileURL: URL?
    @State private var isAudioOnly = false
    @State private var isLoading: Bool
    @State private var pendingLocalMediaPath: String?
    @State private var isLoadingLocalMedia = false
    @State private var localMediaProgress: FileDownloadProgress?
    @State private var failedMessage: String?
    @State private var fullscreenImage: IdentifiablePreviewImage?
    @State private var player: AVPlayer?
    @State private var reloadToken = 0

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "webm"]
    private static let audioExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "ogg"]

    init(alt: String, source: String, fileRoot: String?) {
        self.alt = alt
        self.source = source
        self.fileRoot = fileRoot
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = "\(fileRoot ?? "")|\(trimmed)"
        let memHit = ClaudeInlineMediaImageCache.shared.memoryImage(forKey: cacheKey)
        _image = State(initialValue: memHit)
        _isLoading = State(initialValue: memHit == nil)
    }

    private var displayCaption: String {
        let trimmed = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if let url = URL(string: source) {
            if let path = ClaudePathLinker.path(from: url, root: fileRoot) {
                return (path as NSString).lastPathComponent
            }
            if !url.lastPathComponent.isEmpty && url.lastPathComponent != "/" {
                return url.lastPathComponent
            }
        }
        return "媒体"
    }

    private var placeholderHeight: CGFloat {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = "\(fileRoot ?? "")|\(trimmed)"
        if let ratio = ClaudeInlineMediaImageCache.shared.cachedAspectRatio(forKey: cacheKey), ratio > 0.1 {
            return min(340, max(120, 354 / ratio))
        }
        return 220
    }

    private func setImageWithoutBounce(_ newImage: UIImage?) {
        var tx = Transaction()
        tx.disablesAnimations = true
        withTransaction(tx) {
            image = newImage
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let image {
                Button {
                    ClaudeHaptics.selection()
                    fullscreenImage = IdentifiablePreviewImage(image: image, title: displayCaption)
                } label: {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: .infinity, maxHeight: 340)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                        )
                }
                .buttonStyle(.plain)
            } else if let player {
                if isAudioOnly {
                    ClaudeInlineAudioBar(player: player, title: displayCaption)
                } else {
                    VideoPlayer(player: player)
                        .frame(height: 220)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                        )
                }
            } else if let pendingPath = pendingLocalMediaPath {
                Button {
                    guard !isLoadingLocalMedia else { return }
                    ClaudeHaptics.selection()
                    Task { await loadPendingLocalMedia(path: pendingPath) }
                } label: {
                    HStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(ClaudePalette.ink.opacity(0.08))
                                .frame(width: 38, height: 38)
                            if isLoadingLocalMedia {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: isAudioOnly ? "waveform" : "play.fill")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(ClaudePalette.ink)
                            }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(displayCaption)
                                    .font(BoardFont.sans(14, weight: .medium))
                                    .foregroundStyle(ClaudePalette.ink)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if isLoadingLocalMedia, let percent = localMediaProgress?.percentText {
                                    Spacer(minLength: 4)
                                    Text(percent)
                                        .font(BoardFont.sans(12.5, weight: .semibold).monospacedDigit())
                                        .foregroundStyle(BoardTheme.accent)
                                }
                            }
                            if isLoadingLocalMedia, let progress = localMediaProgress {
                                if let fraction = progress.fraction {
                                    ProgressView(value: fraction)
                                        .progressViewStyle(.linear)
                                        .tint(BoardTheme.accent)
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.linear)
                                        .tint(BoardTheme.accent)
                                }
                                HStack(spacing: 8) {
                                    Text(progress.speedText)
                                        .font(BoardFont.sans(11.5, weight: .medium).monospacedDigit())
                                        .foregroundStyle(ClaudePalette.ink)
                                    Spacer(minLength: 6)
                                    Text(progress.sizeText)
                                        .font(BoardFont.sans(11.5).monospacedDigit())
                                        .foregroundStyle(ClaudePalette.secondaryInk)
                                }
                            } else {
                                Text(isLoadingLocalMedia ? "正在连接…" : (isAudioOnly ? "点按加载并播放音频" : "点按加载并播放视频"))
                                    .font(BoardFont.sans(12))
                                    .foregroundStyle(ClaudePalette.secondaryInk)
                            }
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                    )
                }
                .buttonStyle(.plain)
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载 \(displayCaption)…")
                        .font(BoardFont.sans(12.5))
                        .foregroundStyle(ClaudePalette.tertiaryInk)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: placeholderHeight)
                .background(ClaudePalette.softCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                )
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                    Text(failedMessage ?? displayCaption)
                        .font(BoardFont.sans(13))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("重试") {
                        ClaudeHaptics.selection()
                        reloadToken += 1
                    }
                    .font(BoardFont.sans(12.5, weight: .medium))
                    .foregroundStyle(BoardTheme.accent)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
                )
            }

            if !alt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (image != nil || player != nil) {
                Text(alt)
                    .font(BoardFont.sans(12))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
        }
        .task(id: "\(source)|\(reloadToken)") { await loadMedia(forceReload: reloadToken > 0) }
        .onDisappear { player?.pause() }
        .fullScreenCover(item: $fullscreenImage) { target in
            UpgradableImagePreview(preview: target) {
                fullscreenImage = nil
            }
            .task { await upgradeFullscreenImageIfNeeded(target) }
        }
    }

    private func loadMedia(forceReload: Bool = false) async {
        failedMessage = nil
        player = nil
        mediaFileURL = nil
        pendingLocalMediaPath = nil
        isAudioOnly = false

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let cacheKey = "\(fileRoot ?? "")|\(trimmed)"
        if !forceReload, image != nil {
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }

        if !forceReload, let cached = ClaudeInlineMediaImageCache.shared.image(forKey: cacheKey) {
            setImageWithoutBounce(cached)
            return
        }
        image = nil

        // 1. data:image/...;base64,...
        if lower.hasPrefix("data:image/"), let comma = trimmed.firstIndex(of: ",") {
            let b64 = String(trimmed[trimmed.index(after: comma)...])
            if let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters),
               let img = UIImage(data: data) {
                ClaudeInlineMediaImageCache.shared.store(img, forKey: cacheKey)
                setImageWithoutBounce(img)
                return
            }
        }

        guard let url = URL(string: trimmed) else {
            failedMessage = "无法解析媒体地址"
            return
        }

        // 2. t3-context://v1/image/<id>
        if let ctx = ClaudePathLinker.contextLink(from: url), ctx.kind == "image" {
            if let data = try? await T3CodeBackend.shared.attachmentData(
                attachmentId: ctx.id,
                fileName: displayCaption,
                mimeType: "image/png"
            ), let img = await ClaudeInlineMediaImageCache.shared.storeCompressedPreview(rawData: data, forKey: cacheKey) {
                setImageWithoutBounce(img)
                return
            }
            failedMessage = "无法加载上下文图片"
            return
        }

        // 3. 本地 Mac 路径（tbpath: / file: / 相对路径）
        if let localPath = ClaudePathLinker.path(from: url, root: fileRoot) {
            let ext = (localPath as NSString).pathExtension.lowercased()
            if Self.videoExtensions.contains(ext) || Self.audioExtensions.contains(ext) {
                isAudioOnly = Self.audioExtensions.contains(ext)
                pendingLocalMediaPath = localPath
                return
            }
            do {
                let payload = try await MacFileClient.shared.read(path: localPath)
                guard let data = payload.rawData else {
                    failedMessage = "文件暂无可预览内容"
                    return
                }
                if let decoded = await ClaudeInlineMediaImageCache.shared.storeCompressedPreview(rawData: data, forKey: cacheKey) {
                    setImageWithoutBounce(decoded)
                    return
                }
                failedMessage = "无法解码本地媒体"
            } catch {
                failedMessage = error.localizedDescription
            }
            return
        }

        // 4. 网络媒体（http/https）
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            let ext = url.pathExtension.lowercased()
            if Self.videoExtensions.contains(ext) || Self.audioExtensions.contains(ext) {
                isAudioOnly = Self.audioExtensions.contains(ext)
                player = AVPlayer(url: url)
                return
            }
            do {
                let (data, _) = try await URLSession.shared.data(from: url)
                if let img = await ClaudeInlineMediaImageCache.shared.storeCompressedPreview(rawData: data, forKey: cacheKey) {
                    setImageWithoutBounce(img)
                    return
                }
                failedMessage = "无法解码网络图片"
            } catch {
                failedMessage = "网络图片加载失败"
            }
            return
        }

        failedMessage = "暂不支持该媒体协议"
    }

    /// 用户点开全屏看大图时，按需加载并缓存高清原图（先显示压缩预览，避免黑屏等待）。
    private func upgradeFullscreenImageIfNeeded(_ preview: IdentifiablePreviewImage) async {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let cacheKey = "\(fileRoot ?? "")|\(trimmed)"
        if let cachedFull = ClaudeInlineMediaImageCache.shared.fullImageData(forKey: cacheKey),
           let fullImg = await Task.detached(priority: .userInitiated, operation: {
               MediaDiskCache.downsample(data: cachedFull, maxPixelSize: 2048) ?? UIImage(data: cachedFull)
           }).value {
            if !Task.isCancelled { preview.image = fullImg }
            return
        }
        guard let url = URL(string: trimmed) else { return }
        preview.isUpgradingHD = true
        defer { preview.isUpgradingHD = false }
        var fetchedData: Data?
        if let ctx = ClaudePathLinker.contextLink(from: url), ctx.kind == "image" {
            fetchedData = try? await T3CodeBackend.shared.attachmentData(
                attachmentId: ctx.id,
                fileName: displayCaption,
                mimeType: "image/png"
            )
        } else if let localPath = ClaudePathLinker.path(from: url, root: fileRoot) {
            fetchedData = try? await MacFileClient.shared.read(path: localPath).rawData
        } else if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            fetchedData = try? await URLSession.shared.data(from: url).0
        }
        guard let data = fetchedData, !data.isEmpty else { return }
        if let compressed = await Task.detached(priority: .userInitiated, operation: {
            MediaDiskCache.compressedImageData(from: data, maxPixelSize: 2048, jpegQuality: 0.86)
        }).value {
            ClaudeInlineMediaImageCache.shared.saveFullImageData(compressed.data, forKey: cacheKey)
            if !Task.isCancelled { preview.image = compressed.image }
        }
    }

    private func loadPendingLocalMedia(path localPath: String) async {
        isLoadingLocalMedia = true
        localMediaProgress = nil
        defer {
            isLoadingLocalMedia = false
            localMediaProgress = nil
        }
        let ext = (localPath as NSString).pathExtension.lowercased()
        do {
            let payload = try await MacFileClient.shared.read(path: localPath) { progress in
                Task { @MainActor in
                    localMediaProgress = progress
                }
            }
            guard let data = payload.rawData else {
                pendingLocalMediaPath = nil
                failedMessage = "文件暂无可预览内容"
                return
            }
            if let cachedURL = QuickLookPreviewCache.write(
                data: data,
                name: (localPath as NSString).lastPathComponent,
                defaultExtension: ext.isEmpty ? (isAudioOnly ? "m4a" : "mp4") : ext
            ) {
                mediaFileURL = cachedURL
                pendingLocalMediaPath = nil
                let avPlayer = AVPlayer(url: cachedURL)
                player = avPlayer
                avPlayer.play()
                return
            }
            pendingLocalMediaPath = nil
            failedMessage = "无法播放本地媒体"
        } catch {
            pendingLocalMediaPath = nil
            failedMessage = error.localizedDescription
        }
    }
}

struct ClaudeInlineAudioBar: View {
    let player: AVPlayer
    let title: String
    @State private var isPlaying = false

    var body: some View {
        HStack(spacing: 12) {
            Button {
                ClaudeHaptics.selection()
                if isPlaying {
                    player.pause()
                    isPlaying = false
                } else {
                    if let item = player.currentItem, item.currentTime() >= item.duration, item.duration.seconds.isFinite {
                        player.seek(to: .zero)
                    }
                    player.play()
                    isPlaying = true
                }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 34, height: 34)
                    .background(BoardTheme.accent, in: Circle())
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(BoardFont.sans(13.5, weight: .medium))
                    .foregroundStyle(ClaudePalette.ink)
                    .lineLimit(1)
                Text(isPlaying ? "正在播放音频" : "点击播放音频")
                    .font(BoardFont.sans(11.5))
                    .foregroundStyle(ClaudePalette.secondaryInk)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.65), lineWidth: 0.8)
        )
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)) { notification in
            guard let finishedItem = notification.object as? AVPlayerItem,
                  finishedItem === player.currentItem else { return }
            isPlaying = false
        }
        .onDisappear {
            player.pause()
            isPlaying = false
        }
    }
}

// MARK: - <details>/<summary> 折叠块

private struct ClaudeDetailsBlockCard: View {
    let summary: String
    let bodyMarkdown: String
    let bodySize: CGFloat
    let fileRoot: String?
    let fontScale: String

    @State private var isExpanded: Bool

    init(
        summary: String,
        bodyMarkdown: String,
        initiallyOpen: Bool,
        bodySize: CGFloat,
        fileRoot: String?,
        fontScale: String
    ) {
        self.summary = summary
        self.bodyMarkdown = bodyMarkdown
        self.bodySize = bodySize
        self.fileRoot = fileRoot
        self.fontScale = fontScale
        _isExpanded = State(initialValue: initiallyOpen)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                ClaudeHaptics.selection()
                withAnimation(ClaudeMotion.snappy) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(ClaudePalette.secondaryInk)
                        .frame(width: 14)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    ClaudeInlineMarkdown.text(summary, baseSize: max(13.5, bodySize - 0.5), defaultWeight: .medium)
                        .foregroundStyle(ClaudePalette.ink)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && !bodyMarkdown.isEmpty {
                Rectangle()
                    .fill(ClaudePalette.border.opacity(0.6))
                    .frame(height: 0.7)
                    .padding(.horizontal, 12)
                ClaudeMarkdownView(
                    text: bodyMarkdown,
                    bodySize: max(13.5, bodySize - 0.5),
                    fileRoot: fileRoot,
                    fontScale: fontScale
                )
                .padding(12)
                .transition(.opacity)
            }
        }
        .background(ClaudePalette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ClaudePalette.border.opacity(0.75), lineWidth: 0.8)
        )
    }
}

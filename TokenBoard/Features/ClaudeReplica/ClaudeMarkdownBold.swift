import Foundation

enum ClaudeMarkdownBold {
    private static let inlineTokens = try! NSRegularExpression(
        pattern: #"""
        \\. |
        (?<!\x60)(?<code>\x60+)(?!\x60)[\s\S]*?(?<!\x60)\k<code>(?!\x60) |
        (?<=\])\((?:\\.|[^\\()\r\n]|\([^()\r\n]*\))*\) |
        (?<bold>(?<!\*)\*\*(?![\s*])
            (?: \\. | (?<!\x60)(?<inner>\x60+)(?!\x60)[^\r\n]*?(?<!\x60)\k<inner>(?!\x60)
                | [^*\\\x60\r\n] )+
            (?<!\s)\*\*(?!\*)
        )
        """#,
        options: .allowCommentsAndWhitespace
    )

    static func fixCjkBold(_ text: String) -> String {
        guard text.contains("**") else { return text }

        var result = ""
        var cursor = text.startIndex
        for match in inlineTokens.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let bold = Range(match.range(withName: "bold"), in: text) else { continue }
            let inner = text[bold].dropFirst(2).dropLast(2)
            let previous = bold.lowerBound == text.startIndex ? nil : text[text.index(before: bold.lowerBound)]
            let next = bold.upperBound == text.endIndex ? nil : text[bold.upperBound]
            let needsLeftSpace = isWord(previous) && isPunctuationOrSymbol(inner.first)
            let needsRightSpace = isWord(next) && isPunctuationOrSymbol(inner.last)
            guard needsLeftSpace || needsRightSpace else { continue }

            result.append(contentsOf: text[cursor..<bold.lowerBound])
            if needsLeftSpace { result.append("\u{200A}") }
            result.append(contentsOf: text[bold])
            if needsRightSpace { result.append("\u{200A}") }
            cursor = bold.upperBound
        }
        guard cursor != text.startIndex else { return text }
        result.append(contentsOf: text[cursor...])
        return result
    }

    private static func isWord(_ character: Character?) -> Bool {
        character?.isLetter == true || character?.isNumber == true
    }

    private static func isPunctuationOrSymbol(_ character: Character?) -> Bool {
        character?.isPunctuation == true || character?.isSymbol == true
    }
}

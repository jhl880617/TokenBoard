import Foundation

@main
enum ClaudeMarkdownBoldChecks {
    static func main() throws {
        let hairSpace = "\u{200A}"
        let cases: [(String, String)] = [
            ("显示**“你好”**时", "显示\(hairSpace)**“你好”**\(hairSpace)时"),
            ("第**（1）**步", "第\(hairSpace)**（1）**\(hairSpace)步"),
            ("到**「这里」**，再**（继续）**走", "到\(hairSpace)**「这里」**，再\(hairSpace)**（继续）**\(hairSpace)走"),
            ("改为**`AG`**吧", "改为\(hairSpace)**`AG`**\(hairSpace)吧"),
            ("正常**加粗**文本", "正常**加粗**文本"),
            ("`显示**“你好”**时`", "`显示**“你好”**时`"),
            ("``显示`**“你好”**\n时``", "``显示`**“你好”**\n时``"),
            ("显示\\**“你好”**时", "显示\\**“你好”**时"),
            ("[链接](https://example.com/a**（1）**b)", "[链接](https://example.com/a**（1）**b)"),
            ("上一行**“未完成”\n下一行", "上一行**“未完成”\n下一行"),
        ]

        for (source, expected) in cases {
            precondition(ClaudeMarkdownBold.fixCjkBold(source) == expected, "加粗修复结果不符：\(source)")
            precondition(ClaudeMarkdownBold.fixCjkBold(expected) == expected, "重复修复改变了正文：\(source)")
        }

        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let attributed = try AttributedString(
            markdown: ClaudeMarkdownBold.fixCjkBold("显示**“你好”**时"),
            options: options
        )
        let boldText = attributed.runs
            .filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }
            .map { String(attributed[$0.range].characters) }
            .joined()
        precondition(boldText == "“你好”", "Markdown 渲染器未识别中文引号内的加粗")
        print("中文 Markdown 加粗校验通过（\(cases.count) 组输入和 1 组解析结果）")
    }
}

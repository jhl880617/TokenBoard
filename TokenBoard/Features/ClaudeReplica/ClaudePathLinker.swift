import Foundation

/// 把正文里的文件路径变成可点的链接。规则对齐 T3 的 `packages/shared/src/markdownLinks.ts`：
/// 绝对路径、`~/` 路径、相对路径（按会话项目根解析）、行内代码里的路径，以及 `:12` / `:12:5` / `#L12` 定位后缀。
/// 用自定义 scheme `tbpath:` + base64url 承载**绝对**路径，避免路径里的 `/`、`:` 破坏 URL。
enum ClaudePathLinker {
    static let scheme = "tbpath"

    /// 裸路径：可选中 ASCII + 常见符号，末尾可选 `:行[:列|-末行]`。
    private static let barePathPattern = try! NSRegularExpression(
        pattern: #"(?<![\w/.:~-])(~?/|\.{1,2}/)?(?:[\p{L}\p{M}\p{N}._$+@()\[\]&',!%?#=-]+/)*(?:[\p{L}\p{M}\p{N}._$+@()\[\]&',!%?#=-]+)?(?::\d+(?::\d+|-\d+)?|#L\d+(?:C\d+|-L?\d+)?)?"#,
        options: [.useUnicodeWordBoundaries]
    )
    private static let inlineCodePattern = try! NSRegularExpression(pattern: #"`([^`\n]*)`"#)
    private static let markdownLinkPattern = try! NSRegularExpression(pattern: #"(!?)\[([^\]\n]*)\]\(([^)\n]+)\)"#)
    private static let existingLinkPattern = try! NSRegularExpression(pattern: #"\]\([^)\n]*\)"#)
    private static let positionSuffixPattern = try! NSRegularExpression(
        pattern: #"(?::\d+(?::\d+|-\d+)?|#L\d+(?:C\d+|-L?\d+)?)$"#,
        options: [.caseInsensitive]
    )
    private static let elidedSegmentPattern = try! NSRegularExpression(
        pattern: #"(?:^|/)(?:\.{3,}|…)(?:/|$)"#
    )
    private static let escapedCurrencyPattern = try! NSRegularExpression(pattern: #"^~?\\\$\d"#)

    /// 无扩展名但确实是文件的常见名字。
    private static let extensionlessNames: Set<String> = [
        "Makefile", "makefile", "Dockerfile", "Containerfile", "Justfile", "Rakefile",
        "Gemfile", "Procfile", "Brewfile", "Caddyfile", "Vagrantfile", "Jenkinsfile", "Podfile",
        "LICENSE", "README", "CHANGELOG",
    ]

    nonisolated(unsafe) private static let linkCache: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 300
        return cache
    }()

    /// - Parameter root: 会话项目根目录；给了才能解析相对路径（如 `TokenBoard/App/App.swift:12`）。
    static func link(_ text: String, root: String? = nil) -> String {
        guard text.contains("/") || text.contains("`") else { return text }
        let cacheKey: NSString? = text.utf16.count <= 65_536
            ? "\(root ?? "")\u{0}\(text)" as NSString
            : nil
        if let cacheKey, let cached = linkCache.object(forKey: cacheKey) {
            return cached as String
        }
        var output = ""
        for piece in splitFences(text) {
            switch piece {
            case .fence(let raw):
                output += raw
            case .plain(let raw):
                output += linkPlain(raw, root: root)
            }
        }
        if let cacheKey {
            linkCache.setObject(output as NSString, forKey: cacheKey)
        }
        return output
    }

    /// 从 `tbpath:`、`file:` 或无 scheme 本地路径链接取出可访问的路径。
    static func path(from url: URL, root: String? = nil) -> String? {
        if url.scheme == scheme {
            var encoded = url.absoluteString
            if let range = encoded.range(of: "\(scheme):") {
                encoded = String(encoded[range.upperBound...])
            }
            if let cut = encoded.firstIndex(where: { $0 == "?" || $0 == "#" }) {
                encoded = String(encoded[..<cut])
            }
            return decode(encoded)
        }
        if url.scheme?.lowercased() == "file" {
            let decoded = url.path.removingPercentEncoding ?? url.path
            return decoded.isEmpty ? nil : decoded
        }
        if url.scheme == nil {
            let raw = url.path.removingPercentEncoding ?? url.path
            return resolve(raw, root: root, allowRelativeSingleFile: true)
        }
        return nil
    }

    /// 解析 `t3-thread://v2/<envId>/<threadId>` 或 `t3-thread://<threadId>` 链接中的目标线程 ID。
    static func threadID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "t3-thread" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let last = parts.last, !last.isEmpty {
            return last
        }
        if let host = url.host, !host.isEmpty, host != "v2", host != "v1" {
            return host
        }
        return nil
    }

    /// 解析 `t3-context://v1/<kind>/<contextId>` 链接。
    static func contextLink(from url: URL) -> (kind: String, id: String)? {
        guard url.scheme?.lowercased() == "t3-context" else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if parts.count >= 2 {
            return (kind: parts[0], id: parts[1])
        }
        if let host = url.host, host != "v1", host != "v2", let id = parts.first {
            return (kind: host, id: id)
        }
        return nil
    }

    // MARK: - 分段：跳过 ``` 代码块（块内路径不转链接）

    private enum Piece {
        case plain(String)
        case fence(String)
    }

    private static func splitFences(_ text: String) -> [Piece] {
        var pieces: [Piece] = []
        var plain = ""
        var fenceChar: Character?
        var fenceLength = 0

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            if let open = fenceChar {
                plain.append(contentsOf: line)
                plain.append("\n")
                let marker = trimmed.prefix(while: { $0 == open })
                if marker.count >= fenceLength, trimmed.dropFirst(marker.count).trimmingCharacters(in: .whitespaces).isEmpty {
                    pieces.append(.fence(plain))
                    plain = ""
                    fenceChar = nil
                    fenceLength = 0
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let marker = trimmed.prefix(while: { $0 == "`" || $0 == "~" })
                if !plain.isEmpty {
                    pieces.append(.plain(plain))
                    plain = ""
                }
                fenceChar = marker.first
                fenceLength = marker.count
                plain.append(contentsOf: line)
                plain.append("\n")
                continue
            }
            plain.append(contentsOf: line)
            plain.append("\n")
        }
        if !plain.isEmpty { pieces.append(fenceChar == nil ? .plain(plain) : .fence(plain)) }
        return pieces
    }

    // MARK: - 正文：行内代码里的路径 + 裸路径

    private static func linkPlain(_ text: String, root: String?) -> String {
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)

        var edits: [(NSRange, String)] = []
        var reserved: [NSRange] = []

        // 1. 先处理既有 Markdown 链接/图片 `[label](path)`、`![alt](path)`：
        // 如果是本地路径（含 `file://`、绝对路径、`~/` 或相对路径），统一改写成 `tbpath:`，
        // 避免 iOS Text 点开 `file://` 或带空格/中文路径时无响应。
        for match in markdownLinkPattern.matches(in: text, range: full) {
            reserved.append(match.range)
            let bang = ns.substring(with: match.range(at: 1))
            let label = ns.substring(with: match.range(at: 2))
            var rawTarget = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespacesAndNewlines)
            if rawTarget.hasPrefix("<"), rawTarget.hasSuffix(">"), rawTarget.count >= 2 {
                rawTarget = String(rawTarget.dropFirst().dropLast())
            }
            let lower = rawTarget.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:")
                || lower.hasPrefix("data:") || lower.hasPrefix("t3-thread:") || lower.hasPrefix("t3-context:")
                || lower.hasPrefix("\(scheme):") || lower.hasPrefix("#") {
                continue
            }
            let candidate: String
            if lower.hasPrefix("file://") {
                let parsedPath = URL(string: rawTarget)?.path
                    ?? String(rawTarget.dropFirst("file://".count))
                candidate = parsedPath.removingPercentEncoding ?? parsedPath
            } else {
                candidate = rawTarget.removingPercentEncoding ?? rawTarget
            }
            guard let target = resolve(candidate, root: root, allowRelativeSingleFile: true, allowSpacesInRelative: true),
                  let encoded = encode(target) else { continue }
            edits.append((match.range, "\(bang)[\(label)](\(scheme):\(encoded))"))
        }

        // 2. 处理行内代码：内容像路径就整段变成链接（T3 同样把 `src/a.ts:12` 当链接）。
        let inlineCodeMatches = inlineCodePattern.matches(in: text, range: full)
        for match in inlineCodeMatches {
            if reserved.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) { continue }
            let inner = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            guard let target = resolve(inner, root: root), let encoded = encode(target) else { continue }
            edits.append((match.range, "[\(inner)](\(scheme):\(encoded))"))
        }

        // 3. 再处理裸路径：跳过已生成的链接、行内代码与既有 markdown 链接。
        reserved += edits.map(\.0)
            + inlineCodeMatches.map(\.range)
            + existingLinkPattern.matches(in: text, range: full).map(\.range)
        for match in barePathPattern.matches(in: text, range: full) {
            var range = match.range
            guard range.length > 1 else { continue }
            if reserved.contains(where: { NSIntersectionRange($0, range).length > 0 }) { continue }
            if edits.contains(where: { NSIntersectionRange($0.0, range).length > 0 }) { continue }
            // 绝对路径里可能带空格（`/Users/me/Mobile Documents/a.md`），向后吞并空格后的路径片段。
            let head = ns.substring(with: range)
            if head.hasPrefix("/") || head.hasPrefix("~/") {
                let end = extendedEnd(ns, from: range.location + range.length)
                range = NSRange(location: range.location, length: end - range.location)
            }
            let raw = ns.substring(with: range)
            guard !isElidedPrefix(ns, at: range.location) else { continue }
            guard let target = resolve(raw, root: root), let encoded = encode(target) else { continue }
            edits.append((range, "[\(raw)](\(scheme):\(encoded))"))
        }
        guard !edits.isEmpty else { return text }

        var output = ""
        var cursor = 0
        for (range, replacement) in edits.sorted(by: { $0.0.location < $1.0.location }) {
            guard range.location >= cursor else { continue }
            output += ns.substring(with: NSRange(location: cursor, length: range.location - cursor))
            output += replacement
            cursor = range.location + range.length
        }
        output += ns.substring(from: cursor)
        return output
    }

    // MARK: - 判定与解析

    /// 把候选文本解析成可访问的路径；不像路径就返回 nil。
    static func resolve(
        _ raw: String,
        root: String?,
        allowRelativeSingleFile: Bool = false,
        allowSpacesInRelative: Bool = false
    ) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let range = positionSuffixPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))?.range {
            text = (text as NSString).substring(to: range.location)
        }
        guard !text.isEmpty else { return nil }
        if elidedSegmentPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
            return nil
        }
        if escapedCurrencyPattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil {
            return nil
        }
        if text.contains("://") || text.hasPrefix("//") { return nil }
        // 行内代码里的 `curl /tmp/x.png` 是命令不是路径：带空格时默认只认用户根下的真实目录名；
        // Markdown 显式链接 `[图](output/最终版 01.png)` 允许相对路径含空格。
        if text.contains(" ") && !allowSpacesInRelative {
            let allowed = ["/Users/", "/Volumes/", "/private/var/", "~/"].contains { text.hasPrefix($0) }
            guard allowed else { return nil }
        }

        // 保留 `~/` 原样交给 Mac 侧 `os.path.expanduser` 展开（iOS 的 NSHomeDirectory 是手机沙盒路径）。
        if text.hasPrefix("~/") {
            return looksLikePath(String(text.dropFirst(1)), absolute: true) ? text : nil
        }
        if text.hasPrefix("/") {
            return looksLikePath(text, absolute: true) ? text : nil
        }
        if text.hasPrefix("./") || text.hasPrefix("../") {
            guard let root else { return nil }
            return normalized(root + "/" + text)
        }
        guard let root else { return nil }
        if text.contains("/"), looksLikePath(text, absolute: false) {
            return normalized(root + "/" + text)
        }
        if allowRelativeSingleFile, !text.contains("/"), text.contains("."), !text.hasPrefix(".") {
            return normalized(root + "/" + text)
        }
        return nil
    }

    private static func looksLikePath(_ text: String, absolute: Bool) -> Bool {
        let segments = text.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.isEmpty else { return false }
        // 至少两段（`/tmp`、`/Users` 这种单段根目录不转链接，容易误伤）。
        if segments.count < 2 && !text.hasSuffix("/") {
            if absolute { return false }
        }
        if text.hasSuffix("/") { return true }
        let last = String(segments[segments.count - 1])
        if extensionlessNames.contains(last) { return true }
        if last.contains("."), !last.hasPrefix(".") { return true }
        return segments.count >= 2 && absolute
    }

    /// `…/foo/bar.swift`、`.../foo` 是省略过的路径，点开也没有意义。
    private static func isElidedPrefix(_ ns: NSString, at location: Int) -> Bool {
        guard location > 0 else { return false }
        let before = ns.character(at: location - 1)
        if before == 0x2026 { return true }              // …
        guard before == 0x2E, location > 2 else { return false } // .
        return ns.character(at: location - 2) == 0x2E
    }

    /// 从 `start` 往后吞并「空格 + 路径片段」，遇到不像路径的单词就停。
    private static func extendedEnd(_ ns: NSString, from start: Int) -> Int {
        var index = start
        while true {
            while index < ns.length, isPathChar(ns.character(at: index)) { index += 1 }
            guard index < ns.length, ns.character(at: index) == 0x20 else { return index }
            var end = index + 1
            while end < ns.length, isPathChar(ns.character(at: end)) { end += 1 }
            guard end > index + 1 else { return index }
            let token = ns.substring(with: NSRange(location: index + 1, length: end - index - 1))
            let followedBySlash = end < ns.length && ns.character(at: end) == 0x2F
            let previousSlash = index > 0 && ns.character(at: index - 1) == 0x2F
            let connector = token == "-" || token == "&"
            guard connector || followedBySlash || token.contains(".") || previousSlash else { return index }
            index = end
        }
    }

    private static func isPathChar(_ c: unichar) -> Bool {
        c == 0x2F || isPathWord(c)
    }

    /// 只认 ASCII 路径字符：中文句子里的「的」「和」不能当成路径片段。
    private static func isPathWord(_ c: unichar) -> Bool {
        guard c < 0x80 else { return false }
        switch c {
        case 0x30...0x39, 0x41...0x5A, 0x61...0x7A: return true  // 0-9 A-Z a-z
        default:
            return [0x2E, 0x5F, 0x2D, 0x24, 0x2B, 0x40, 0x28, 0x29, 0x5B, 0x5D].contains(c)
        }
    }

    private static func normalized(_ path: String) -> String {
        let comps = path.split(separator: "/", omittingEmptySubsequences: true)
        var stack: [Substring] = []
        for comp in comps {
            switch comp {
            case ".": continue
            case "..":
                if !stack.isEmpty { stack.removeLast() }
            default: stack.append(comp)
            }
        }
        return "/" + stack.joined(separator: "/")
    }

    private static func encode(_ path: String) -> String? {
        guard let data = path.data(using: .utf8) else { return nil }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decode(_ encoded: String) -> String? {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

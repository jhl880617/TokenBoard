import Foundation

/// 使用与会话页相同的模型检查分组查找和翻页，不依赖界面、网络或本地会话。
@main
struct CodeTranscriptSearchChecks {
    static func main() async throws {
        try await checkSearch()
        checkWindows()
        try await measureUpdates()
    }

    private static func item(_ id: Int, _ text: String, role: String = "user") -> CodeTimelineItem {
        CodeTimelineItem(id: "m\(id)", role: role, text: text, thinking: "", model: nil,
                         durationMs: nil, tokensBefore: nil, sourceClient: "fixture", timestamp: "", toolCall: nil)
    }

    private static func checkSearch() async throws {
        var tool = item(1, "", role: "tool")
        tool.toolCall = CodeToolCall(id: "t", name: "ReadFile", kind: "read", summary: "打开日志",
                                     arguments: nil, output: "返回结果", isError: false, status: "done",
                                     durationMs: nil, diff: nil)
        var rows = [item(0, "Aaa"), tool, item(2, "打开日志两次", role: "assistant"), item(3, "aaa")]
        rows[0].thinking = "仅在思考过程出现"
        var search = CodeTranscriptSearch()
        func check(_ query: String, _ offsets: [Int], revision: UInt64 = 0) async throws {
            let groups = CodeTimelineGroup.build(from: rows)
            search = try await search.updated(for: query, groups: groups, historyRevision: revision)
            let expected = offsets.map { CodeTranscriptSearch.Hit(id: groups[$0].id, offset: $0) }
            precondition(search.hits == expected && search.ids == Set(expected.map(\.id)))
        }

        try await check("readfile", [1])
        try await check("打开日志", [1])
        try await check("返回结果", [1])
        try await check("仅在思考过程出现", [])
        try await check("AAA", [0, 2])
        rows[3].text = "已更正"
        try await check("AAA", [0])
        rows[3] = item(4, "aaa")
        try await check("AAA", [0, 2])
        rows[3] = item(5, "aaa")
        rows.append(item(6, "AA", role: "assistant"))
        try await check("AAA", [0, 2])
        rows[4].text += "a"
        try await check("AAA", [0, 2, 3])
        rows[0].text = "旧消息已修改"
        try await check("AAA", [2, 3], revision: 1)
        rows.insert(item(-1, "aaa"), at: 0)
        try await check("AAA", [0, 3, 4], revision: 2)
        rows.removeLast(2)
        try await check("AAA", [0], revision: 2)
        try await check("", [], revision: 2)
    }

    private static func checkWindows() {
        let groups = CodeTimelineGroup.build(from: (0..<80).map { item($0, "内容") })
        typealias Window = CodeTranscriptWindow
        precondition(Window(in: [], startingAt: 0) == nil)
        for index in groups.indices {
            let window = Window(in: groups, startingAt: index - Window.step)!
            let range = window.range(in: groups)
            precondition(range.count == Window.pageSize && range.contains(index))
        }
        let latest = Window(in: groups, startingAt: groups.count)!.range(in: groups)
        let older = Window(in: groups, startingAt: latest.lowerBound - Window.step)!
        let previous = older.range(in: groups)
        let newer = Window(in: groups, startingAt: previous.upperBound - Window.step)!
        precondition(previous.contains(latest.lowerBound) && newer.range(in: groups) == latest)

        let page = groups[previous].map(\.id)
        let expanded = CodeTimelineGroup.build(from: (-10..<90).map { item($0, "内容") })
        precondition(expanded[older.range(in: expanded)].map(\.id) == page)
        let short = Array(groups.prefix(3))
        precondition(older.range(in: short) == 0..<3 && older.range(in: []) == 0..<0)
        let held = Window(in: groups, startingAt: 76, fillPage: false)!
        precondition(held.range(in: groups) == 76..<80 && held.range(in: expanded) == 86..<100)
    }

    // 对照原会话页每次查找时扫描全部分组的逻辑。
    private static func fullSearch(_ groups: [CodeTimelineGroup], _ query: String) -> [String] {
        groups.compactMap { group in
            let matches = group.items.contains { item in
                if item.text.localizedCaseInsensitiveContains(query) { return true }
                guard let tool = item.toolCall else { return false }
                return [tool.name, tool.summary, tool.output].contains { $0.localizedCaseInsensitiveContains(query) }
            }
            return matches ? group.id : nil
        }
    }

    private static func measureUpdates() async throws {
        let query = "TokenBoard"
        let groups = CodeTimelineGroup.build(from: (0..<2_000).map { index in
            item(index, index.isMultiple(of: 50) ? query : "长会话中的模拟消息 \(index)",
                 role: index.isMultiple(of: 2) ? "user" : "assistant")
        })
        let initial = try await CodeTranscriptSearch().updated(for: query, groups: groups, historyRevision: 0)
        let frames = (1...12).map { count in
            var next = groups
            next[next.count - 1].items[0].text += query.prefix(count)
            return next
        }
        var full: [Duration] = [], incremental: [Duration] = []
        for pass in 0..<5 {
            var expected: [[String]] = [], actual: [[String]] = []
            func baseline() {
                let start = ContinuousClock.now
                expected = frames.map { fullSearch($0, query) }
                full.append(start.duration(to: .now))
            }
            if pass.isMultiple(of: 2) { baseline() }
            let start = ContinuousClock.now
            var search = initial
            for frame in frames {
                search = try await search.updated(for: query, groups: frame, historyRevision: 0)
                actual.append(search.hits.map(\.id))
            }
            incremental.append(start.duration(to: .now))
            if !pass.isMultiple(of: 2) { baseline() }
            precondition(actual == expected)
        }
        print("查找、流式更新与分页定位通过。\(groups.count) 组消息，首次查询后 \(frames.count) 次尾部更新，"
              + "5 轮耗时中位数，全量 \(full.sorted()[2])，增量 \(incremental.sorted()[2])。")
    }
}

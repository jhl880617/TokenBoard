import Foundation

/// 同一个查询只检查变动的尾部。替换快照、补拉历史或改写旧分组时由内容版本使前缀失效。
struct CodeTranscriptSearch: Sendable {
    struct Hit: Equatable, Sendable {
        let id: String
        let offset: Int
    }

    private(set) var hits: [Hit] = []
    private(set) var ids: Set<String> = []
    private var query = ""
    private var historyRevision: UInt64 = 0
    private var groupCount = 0

    @concurrent
    func updated(for query: String, groups: [CodeTimelineGroup], historyRevision: UInt64) async throws -> Self {
        guard !query.isEmpty else { return Self() }
        let reuse = self.query == query && self.historyRevision == historyRevision && groups.count >= groupCount
        let start = reuse ? max(0, groupCount - 1) : 0
        var result = reuse ? self : Self()
        result.query = query
        result.historyRevision = historyRevision
        result.groupCount = groups.count
        for index in start..<groups.count {
            try Task.checkCancellation()
            let group = groups[index]
            let hit = group.items.contains { item in
                if item.text.localizedCaseInsensitiveContains(query) { return true }
                guard let tool = item.toolCall else { return false }
                return tool.name.localizedCaseInsensitiveContains(query)
                    || tool.summary.localizedCaseInsensitiveContains(query)
                    || tool.output.localizedCaseInsensitiveContains(query)
            }
            if result.hits.last?.offset == index {
                if hit && result.hits.last?.id == group.id { continue }
                result.ids.remove(result.hits.removeLast().id)
            }
            if hit {
                result.hits.append(Hit(id: group.id, offset: index))
                result.ids.insert(group.id)
            }
        }
        return result
    }
}

/// 查找和翻页都保留一页真实高度的内容。新消息追加时固定起点，历史插入时按 ID 重新定位。
struct CodeTranscriptWindow: Equatable {
    static let pageSize = 16
    static let step = pageSize / 2
    private let firstID: String
    private let start: Int

    init?(in groups: [CodeTimelineGroup], startingAt offset: Int, fillPage: Bool = true) {
        guard !groups.isEmpty else { return nil }
        start = max(0, min(offset, groups.count - (fillPage ? Self.pageSize : 1)))
        firstID = groups[start].id
    }

    func range(in groups: [CodeTimelineGroup]) -> Range<Int> {
        let lower: Int
        if groups.indices.contains(start), groups[start].id == firstID {
            lower = start
        } else {
            lower = groups.firstIndex { $0.id == firstID } ?? max(0, groups.count - Self.pageSize)
        }
        return lower..<min(groups.count, lower + Self.pageSize)
    }
}

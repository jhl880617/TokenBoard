import Foundation

/// Reproduces the CodeStore presentation workload, without rendering SwiftUI.
/// Baseline rebuilds all groups after every structural append or tool update.
@main
struct T3TimelinePerformanceChecks {
    private enum Mutation {
        case append(CodeTimelineItem)
        case replace(Int, CodeTimelineItem)
    }

    static func main() {
        let intense = CommandLine.arguments.contains("--long")
        let turnCount = intense ? 1_000 : 300
        let changes = intense ? 240 : 90
        let samples = 3
        var initial: [CodeTimelineItem] = []
        var n = 0
        for turn in 0..<turnCount {
            initial.append(item(id: n, role: "user", stamp: n)); n += 1
            for index in 0..<7 {
                var row = item(id: n, role: index < 5 ? "tool" : "assistant", stamp: n)
                row.runId = "turn-\(turn)"
                if index == 5 { row.phase = "commentary" }
                if index == 6 { row.phase = "final_answer" }
                initial.append(row)
                n += 1
            }
        }
        if CommandLine.arguments.contains("--history-only") {
            historyRebase(initial)
            return
        }
        var mutations: [Mutation] = []
        for offset in 0..<changes {
            if offset % 3 == 0 {
                let index = (offset * 137) % (initial.count - 7) + 1
                var old = initial[index]
                old.durationMs = Double(offset) * 12 + 100
                if old.role == "tool" { old.toolCall?.status = "done" }
                mutations.append(.replace(index, old))
            } else {
                var row = item(id: n + offset, role: offset % 15 == 1 ? "user" : "tool", stamp: n + offset)
                if offset % 5 == 2 { row.thinking = "短推理 · 本轮更新" }
                mutations.append(.append(row))
            }
        }

        var baseline: [Double] = [], changed: [Double] = []
        // Run cold-ish and warm samples in alternating order on identical input.
        for sample in 0..<samples {
            var expected: [CodeTimelineGroup] = [], actual: [CodeTimelineGroup] = []
            func original() {
                let result = before(initial, mutations: mutations)
                baseline.append(result.0); expected = result.1
            }
            func revised() {
                let result = after(initial, mutations: mutations)
                changed.append(result.0); actual = result.1
            }
            if sample % 2 == 0 { original(); revised() }
            else { revised(); original() }
            precondition(expected == actual, "incremental grouping must match full reconstruction")
        }

        // Verify replacement of the current bubble doesn't leave stale collapsed metadata.
        var rows = [item(id: 8_001, role: "assistant", stamp: 1), item(id: 8_002, role: "assistant", stamp: 2)]
        rows[0].text = ""
        rows[0].thinking = ""
        var groups = CodeTimelineGroup.build(from: rows)
        var index = CodeTimelineGroupIndex(groups: groups)
        rows[0].thinking = "fresh reasoning"
        precondition(index.replace(rows[0], at: 0, groups: &groups))
        precondition(groups == CodeTimelineGroup.build(from: rows))
        rows[1].role = "notice"
        precondition(!index.replace(rows[1], at: 1, groups: &groups), "a changed boundary requires a full rebuild")

        // Compare the actual data-model handoff before and after reconstructing a transcript.
        let bytes = (try! JSONEncoder().encode(initial)).count
        let old = baseline.sorted()[samples/2]
        let new = changed.sorted()[samples/2]
        print("timeline-control: rows=\(initial.count) operations=\(mutations.count) inputJSONBytes=\(bytes), matched outputs in \(samples) repetitions")
        print("timeline-control: baselineMs=\(baseline.map { Int($0) }) incrementalMs=\(changed.map { Int($0) }) median=\(Int(old))→\(Int(new))ms")
        historyRebase(initial)
        let bridge = roundTripSnapshot(initial)
        print("timeline-bridge: matched \(initial.count) rows, old JSON conversions \(Int(bridge))ms, new conversions 0")
    }

    private static func historyRebase(_ initial: [CodeTimelineItem]) {
        let older = (0..<176).map { offset -> CodeTimelineItem in
            var row = item(id: -176 + offset, role: offset % 8 == 0 ? "user" : "tool", stamp: offset)
            row.ordinal = -176 + offset
            return row
        }
        let initial = initial.enumerated().map { offset, item -> CodeTimelineItem in
            var row = item
            row.ordinal = offset
            return row
        }
        var latest = initial
        latest[latest.count - 1].text += " latest chunk"
        let existingGroups = CodeTimelineGroup.build(from: initial)
        var liveGroups = existingGroups
        var liveIndex = CodeTimelineGroupIndex(groups: existingGroups)
        precondition(liveIndex.replace(latest.last!, at: latest.count - 1, groups: &liveGroups))

        let oldStart = ContinuousClock.now
        let expectedItems = T3HistoryMerge.prepend(older, to: latest)
        let expectedGroups = CodeTimelineGroup.build(from: expectedItems)
        let oldIndex = CodeTimelineGroupIndex(groups: expectedGroups)
        let before = ms(oldStart.duration(to: .now))

        let preparationStart = ContinuousClock.now
        let prepared = T3PreparedHistory(page: older, current: initial, head: existingGroups.first)
        let offMain = ms(preparationStart.duration(to: .now))
        let newStart = ContinuousClock.now
        let application = prepared.apply(current: latest, groups: liveGroups, index: liveIndex, revisionUnchanged: false)
        guard case .ready(let actualItems, let actualGroups) = application else {
            preconditionFailure("settled prefix must rebase over a changed live tail")
        }
        let newIndex = CodeTimelineGroupIndex(groups: actualGroups)
        let after = ms(newStart.duration(to: .now))
        precondition(actualItems == expectedItems && actualGroups == expectedGroups)
        precondition(newIndex.offset(for: latest.last!.id) == oldIndex.offset(for: latest.last!.id))
        print("history-apply: \(initial.count) live rows, \(older.count) older rows, main-path \(Int(before))→\(String(format: "%.2f", after))ms; prepared \(Int(offMain))ms off main; outputs identical")

        let first = item(id: 99_001, role: "assistant", stamp: 7)
        let previous = item(id: 99_000, role: "tool", stamp: 6)
        let head = CodeTimelineGroup.build(from: [first])
        let join = T3PreparedHistory(page: [previous], current: [first], head: head.first)
        guard case .ready(_, let joined) = join.apply(current: [first], groups: head,
                           index: CodeTimelineGroupIndex(groups: head), revisionUnchanged: true) else {
            preconditionFailure("a page ending mid-response must join the first visible response")
        }
        precondition(joined == CodeTimelineGroup.build(from: [previous, first]))
        var changed = first
        changed.text += " streamed"
        let textChangedHead = CodeTimelineGroup.build(from: [changed])
        guard case .ready(_, let streamed) = join.apply(current: [changed], groups: textChangedHead,
                       index: CodeTimelineGroupIndex(groups: textChangedHead), revisionUnchanged: false) else {
            preconditionFailure("pure text deltas in a boundary response may reuse its prepared summary")
        }
        precondition(streamed == CodeTimelineGroup.build(from: [previous, changed]))
        changed.phase = "commentary"
        let structurallyChangedHead = CodeTimelineGroup.build(from: [changed])
        guard case .needsPreparation = join.apply(current: [changed], groups: structurallyChangedHead,
                       index: CodeTimelineGroupIndex(groups: structurallyChangedHead), revisionUnchanged: false) else {
            preconditionFailure("a changed grouping must never be replaced with an older summary")
        }
    }

    private static func roundTripSnapshot(_ rows: [CodeTimelineItem]) -> Double {
        let start = ContinuousClock.now
        let encoded = try! JSONEncoder().encode(rows)
        let intermediate = try! JSONDecoder().decode(CodeJSONValue.self, from: encoded)
        let restored = intermediate.decode(as: [CodeTimelineItem].self)
        let elapsed = ms(start.duration(to: .now))
        let snapshot = CodeLiveTimelineSnapshot(timeline: rows, approvals: [], queuedRuns: [],
                                               hasMoreHistory: false, session: nil)
        let event = CodeSSEEvent(seq: 1, type: "timeline_sync", sessionId: "fixture",
                                 sourceClient: "t3", timestamp: nil, data: nil, timelineSnapshot: snapshot)
        precondition(restored == event.timelineSnapshot?.timeline)
        // Serialized SSE remains decodable when it cannot carry in-process values.
        let decoded = try! JSONDecoder().decode(CodeSSEEvent.self, from: Data(
            #"{"seq":1,"type":"timeline_sync","data":{"timeline":[]}}"#.utf8
        ))
        precondition(decoded.timelineSnapshot == nil && decoded.data?.t3Array("timeline").isEmpty == true)
        return elapsed
    }

    private static func item(id: Int, role: String, stamp: Int) -> CodeTimelineItem {
        let hh = (stamp / 3600) % 24, mm = (stamp / 60) % 60, ss = stamp % 60
        let date = String(format: "2026-12-15T%02d:%02d:%02d.000Z", hh, mm, ss)
        let tool = role == "tool" ? CodeToolCall(id: "tool-\(id)", name: "fixture", kind: "read", summary: "mock tool",
                                                   arguments: nil, output: "", isError: false, status: "running",
                                                   durationMs: nil, diff: nil) : nil
        return CodeTimelineItem(id: "item-\(id)", role: role,
            text: role == "assistant" ? String(repeating: "合成回复🧪 ", count: 36) : "",
            thinking: "", model: nil, durationMs: nil, tokensBefore: nil, sourceClient: "fixture",
            timestamp: date, toolCall: tool)
    }

    private static func before(_ initial: [CodeTimelineItem], mutations: [Mutation]) -> (Double, [CodeTimelineGroup]) {
        var items = initial
        var groups = CodeTimelineGroup.build(from: items)
        let start = ContinuousClock.now
        for op in mutations {
            switch op {
            case .append(let item): items.append(item)
            case .replace(let index, let item): items[index] = item
            }
            groups = CodeTimelineGroup.build(from: items)
            precondition(groups.last?.items.last?.id == items.last?.id)
        }
        return (ms(start.duration(to: .now)), groups)
    }

    private static func after(_ initial: [CodeTimelineItem], mutations: [Mutation]) -> (Double, [CodeTimelineGroup]) {
        var items = initial
        var groups = CodeTimelineGroup.build(from: items)
        var index = CodeTimelineGroupIndex(groups: groups)
        let start = ContinuousClock.now
        for op in mutations {
            switch op {
            case .append(let item):
                index.append(item, at: items.count, groups: &groups)
                items.append(item)
            case .replace(let position, let item):
                items[position] = item
                if !index.replace(item, at: position, groups: &groups) {
                    groups = CodeTimelineGroup.build(from: items)
                    index = CodeTimelineGroupIndex(groups: groups)
                }
            }
            precondition(groups.last?.items.last?.id == items.last?.id)
        }
        return (ms(start.duration(to: .now)), groups)
    }

    private static func ms(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
}

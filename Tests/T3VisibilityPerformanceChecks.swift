import Foundation

@main
enum T3VisibilityPerformanceChecks {
    static func main() {
        verifyReference()
        verifySummaryReplacements()
        guard !CommandLine.arguments.contains("--check-only") else { return }

        let original = String(repeating: "Original draft 文字🧪. ", count: 400)
        let stitched = (0..<5_000).map { index -> CodeTimelineItem in
            var item = row(index, role: index < 24 && index.isMultiple(of: 8) ? "tool" : "assistant",
                           body: "Draft text", run: "run-\(index / 12)")
            if index.isMultiple(of: 19) { item.delivery = "async" }
            if index.isMultiple(of: 7) { item.phase = "commentary" }
            return item
        }
        let single = (0..<2_400).map { index -> CodeTimelineItem in
            var item = row(index, role: index.isMultiple(of: 6) ? "tool" : "assistant",
                           body: index.isMultiple(of: 5) ? original : "partial update", run: "same")
            if index.isMultiple(of: 89) { item.threadEvent = .init(eventKind: "notice") }
            if index.isMultiple(of: 9) { item.phase = "commentary" }
            return item
        }
        measure(label: "single long response (completed)", frames: 90, items: single, isRunning: false)
        measure(label: "many runs sharing a response (streaming)", frames: 48, items: stitched, isRunning: true)
    }

    private static func row(_ index: Int, role: String = "assistant", body: String = "body",
                            run: String? = nil) -> CodeTimelineItem {
        CodeTimelineItem(id: "item-\(index)", role: role, text: body, thinking: "", model: nil, durationMs: nil,
                         tokensBefore: nil, sourceClient: "fixture", timestamp: "", toolCall: nil, runId: run)
    }

    private static func verifyReference() {
        var seed: UInt64 = 0xc0defeed
        func next(_ max: Int) -> Int {
            seed = seed &* 2_862_933_555_777_941_757 &+ 3_037_000_493
            return Int((seed >> 27) % UInt64(max))
        }
        let texts = ["", " ", " \r\n\u{2000}\t\u{2028}", "\u{200D}", "ñ\u{301}", " 🧪 ", "\u{FEFF}", "\u{200b}"]
        let roles = ["assistant", "assistant", "assistant", "tool", "user"]
        let kinds = ["assistant_message", "todo_list", "proposed_plan", "sent_message", "preview_recording"]
        let phases: [String?] = [nil, nil, "commentary", "final_answer"]
        let runs: [String?] = [nil, "__default__", "run-0", "run-1", "run-2"]
        for value in texts {
            let item = row(0, body: value)
            precondition(item.hasVisibleText == !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        for trial in 0..<500 {
            let size = next(110)
            let rows = (0..<size).map { i -> CodeTimelineItem in
                let id = next(9) == 0 ? next(i + 1) : i // repeated ids exercise the fallback ordering.
                var item = row(id, role: roles[next(roles.count)], body: texts[next(texts.count)],
                               run: runs[next(runs.count)])
                item.itemKind = kinds[next(kinds.count)]
                item.phase = phases[next(phases.count)]
                if next(7) == 0 { item.delivery = "async" }
                if next(13) == 0 { item.threadEvent = .init(eventKind: "fixture") }
                if next(9) == 0 {
                    item.attachments = [.init(kind: "file", name: "a.txt", mimeType: "text/plain")]
                }
                if next(15) == 0 {
                    item.toolCall = .init(id: "tool-\(i)", name: "fixture", kind: "command",
                                          summary: "", arguments: nil, output: "", isError: false,
                                          status: "running", durationMs: nil)
                }
                return item
            }
            for running in [false, true] {
                precondition(CodeTimelineItem.visibleResponseItemIDs(in: rows, isRunning: running)
                             == reference(rows, isRunning: running), "visibility differs in trial \(trial)")
            }
        }
        print("visibility: 500 deterministic mixed-card timelines, idle/streaming, duplicate IDs and Unicode whitespace matched")
    }

    private static func verifySummaryReplacements() {
        var initial = row(0, body: "stream")
        initial.threadEvent = .init(eventKind: "fixture", title: "old")
        var tail = row(1, body: "draft")
        tail.phase = "commentary"
        var current = [initial, tail]
        var groups = CodeTimelineGroup.build(from: current)
        var index = CodeTimelineGroupIndex(groups: groups)
        func replace(_ item: CodeTimelineItem, sameSummary: Bool) {
            precondition(CodeTimelineGroupIndex.sameSummaryInputs(current[0], item) == sameSummary)
            current[0] = item
            precondition(index.replace(item, at: 0, groups: &groups))
            precondition(groups == CodeTimelineGroup.build(from: current))
        }
        var changed = initial
        changed.threadEvent?.title = "new card body"
        changed.contextRecords = [.init(contextId: "file-1", kind: "file", label: "fixture.txt")]
        replace(changed, sameSummary: true)
        precondition(groups[0].items[0].contextRecords?.first?.label == "fixture.txt")
        changed.threadEvent = nil
        replace(changed, sameSummary: false)
        changed.attachments = [.init(kind: "file", name: "file one", mimeType: "text/plain")]
        replace(changed, sameSummary: false)
        changed.attachments?[0] = .init(kind: "file", name: "file two", mimeType: "text/plain")
        replace(changed, sameSummary: true)
        changed.durationMs = 2_400
        replace(changed, sameSummary: false)
        changed.thinking = "still thinking"
        replace(changed, sameSummary: false)
        print("response summary: card contents/references replace the actual item; layout/time/visibility match a full rebuild")
    }

    /// The previous app algorithm (8997a94), retained only as the oracle/A benchmark.
    private static func reference(_ items: [CodeTimelineItem], isRunning: Bool) -> Set<String> {
        var visible = Set<String>()
        for item in items where item.hasAlwaysVisibleCard { visible.insert(item.id) }
        let candidates: [(offset: Int, item: CodeTimelineItem)] = items.enumerated().compactMap { offset, item in
            let hasBody = !item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || item.hasAttachments
            guard item.role == "assistant", !item.hasAlwaysVisibleCard, hasBody, !item.isTodoListItem else { return nil }
            return (offset, item)
        }
        guard !candidates.isEmpty else { return visible }
        for (_, item) in candidates where item.isFinalAnswerItem || item.itemKind == "proposed_plan" || item.hasAttachments {
            visible.insert(item.id)
        }
        var segmentKeys: [String] = []
        var segments: [String: [(offset: Int, item: CodeTimelineItem)]] = [:]
        for entry in candidates {
            let key = entry.item.runId ?? "__default__"
            if segments[key] == nil { segmentKeys.append(key); segments[key] = [] }
            segments[key]?.append(entry)
        }
        for key in segmentKeys {
            guard let rows = segments[key], !rows.contains(where: { visible.contains($0.item.id) }) else { continue }
            let eligible = rows.filter { !$0.item.isCommentaryItem }
            guard let chosen = eligible.last(where: { $0.item.delivery != "async" }) ?? eligible.last else { continue }
            if isRunning, items[(chosen.offset + 1)...].contains(where: { $0.toolCall != nil || $0.role == "tool" }) {
                continue
            }
            visible.insert(chosen.item.id)
        }
        if !isRunning, visible.isEmpty, let last = candidates.last { visible.insert(last.item.id) }
        return visible
    }

    private static func measure(label: String, frames: Int, items: [CodeTimelineItem], isRunning: Bool) {
        var oldTimes: [Double] = [], newTimes: [Double] = []
        for round in 0..<5 {
            var old = Duration.zero, new = Duration.zero
            var input = items
            for frame in 0..<frames {
                input[input.count - 1].text = "Live text \(frame)"
                func run(_ operation: () -> Set<String>, time: inout Duration) -> Set<String> {
                    let started = ContinuousClock.now
                    let result = operation()
                    time += started.duration(to: .now)
                    return result
                }
                let before: Set<String>, after: Set<String>
                if (frame + round).isMultiple(of: 2) {
                    before = run({ reference(input, isRunning: isRunning) }, time: &old)
                    after = run({ CodeTimelineItem.visibleResponseItemIDs(in: input, isRunning: isRunning) }, time: &new)
                } else {
                    after = run({ CodeTimelineItem.visibleResponseItemIDs(in: input, isRunning: isRunning) }, time: &new)
                    before = run({ reference(input, isRunning: isRunning) }, time: &old)
                }
                precondition(before == after)
            }
            oldTimes.append(ms(old)); newTimes.append(ms(new))
        }
        let old = oldTimes.sorted()[2], new = newTimes.sorted()[2]
        print(String(format: "reply visibility: %@; %d rows × %d updates; %.2f → %.2f ms (%.2f×); identical",
                     label, items.count, frames, old, new, old / new))
    }

    private static func ms(_ time: Duration) -> Double {
        Double(time.components.seconds) * 1_000 + Double(time.components.attoseconds) / 1e15
    }
}

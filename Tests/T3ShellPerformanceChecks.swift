import Foundation

/// Projection-only A/B. Uses the same Swift runtime, input and equality oracle for both paths.
@main
struct T3ShellPerformanceChecks {
    static func main() {
        let larger = CommandLine.arguments.contains("--long")
        for (rows, updates, uniqueDates) in [(2_400, 36, true), (2_400, 36, false)]
            + (larger ? [(8_000, 48, true)] : []) {
            run(rowCount: rows, updates: updates, uniqueDates: uniqueDates)
        }
    }

    private static func run(rowCount: Int, updates: Int, uniqueDates: Bool) {
        let date = ISO8601DateFormatter()
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        let startString = date.string(from: start)
        var rows: [CodeJSONValue] = []
        rows.reserveCapacity(rowCount)
        for index in 0..<rowCount {
            let seen = uniqueDates ? date.string(from: start.addingTimeInterval(Double(index * 2))) : startString
            let completed = uniqueDates
                ? date.string(from: start.addingTimeInterval(Double(index * 2 + 1)))
                : startString
            var row: [String: CodeJSONValue] = [
                "id": .string("thread-\(index)"), "title": .string("A completed Code conversation"),
                "createdAt": .string(startString), "updatedAt": .string(completed),
                "projectId": .string("project-\(index % 12)"), "providerInstanceId": .string("codex"),
                "status": .string("idle"), "lastVisitedAt": .string(seen), "latestRunCompletedAt": .string(completed),
                "latestVisibleMessage": .object(["text": .string("A retained preview")]),
                "modelSelection": .object(["instanceId": .string("codex"), "model": .string("fixture")])
            ]
            if index % 6 == 1 {
                row["lineage"] = .object([
                    "relationshipToParent": .string("subagent"), "parentThreadId": .string("thread-\(index - 1)")
                ])
            }
            rows.append(.object(row))
        }
        let projects: [CodeJSONValue] = (0..<12).map {
            .object(["id": .string("project-\($0)"), "workspaceRoot": .string("/fixture/\($0)"),
                     "title": .string("Fixture \($0)")])
        }
        let config: CodeJSONValue = .object(["providers": .array([
            .object(["instanceId": .string("codex"), "driver": .string("codex"), "displayName": .string("Codex")])
        ])])
        func shell(_ rows: [CodeJSONValue]) -> CodeJSONValue {
            .object(["threads": .array(rows), "projects": .array(projects)])
        }

        let base = shell(rows)
        var inputs: [CodeJSONValue] = []
        for patch in 0..<updates {
            let index = (patch * 97 + 1) % rowCount
            var changed = rows[index].objectValue!
            changed["updatedAt"] = .string(date.string(from: start.addingTimeInterval(Double(rowCount * 2 + patch))))
            changed["title"] = .string("A changed conversation \(patch)")
            changed["runtime"] = .object(["status": .string(patch.isMultiple(of: 2) ? "running" : "idle")])
            rows[index] = .object(changed)
            inputs.append(shell(rows))
        }
        func milliseconds(_ duration: Duration) -> Double {
            let c = duration.components
            return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15
        }
        var old: [Double] = []
        var new: [Double] = []
        for round in 0..<3 {
            // Give both paths an initial full projection. Alternate evaluation order
            // so one path does not systematically benefit from the shared date cache.
            var cache = T3ShellPresentationCache()
            _ = cache.read(label: "fixture", config: config) { base }
            _ = T3Mapping.shellPresentation(shell: base, config: config, label: "fixture")
            var oldElapsed = Duration.zero
            var newElapsed = Duration.zero
            for (update, input) in inputs.enumerated() {
                func full() -> T3ShellPresentation {
                    let start = ContinuousClock.now
                    let value = T3Mapping.shellPresentation(shell: input, config: config, label: "fixture")
                    oldElapsed += start.duration(to: .now)
                    return value
                }
                func incremental() -> T3ShellPresentation {
                    let start = ContinuousClock.now
                    cache.invalidate()
                    let value = cache.read(label: "fixture", config: config) { input }
                    newElapsed += start.duration(to: .now)
                    return value
                }
                let reference: T3ShellPresentation
                let revised: T3ShellPresentation
                if (round + update).isMultiple(of: 2) {
                    reference = full(); revised = incremental()
                } else {
                    revised = incremental(); reference = full()
                }
                precondition(reference.byID == revised.byID && reference.activeIDs == revised.activeIDs)
                precondition(reference.status == revised.status && reference.list.sessions == revised.list.sessions)
                precondition(reference.list.projects == revised.list.projects)
                precondition(reference.list.subagentsByParent == revised.list.subagentsByParent)
            }
            precondition(cache.rowMappingCount == rowCount + updates)
            old.append(milliseconds(oldElapsed))
            new.append(milliseconds(newElapsed))
        }
        let baseline = old.sorted()[1], current = new.sorted()[1]
        print("shell-projection: rows=\(rowCount) updates=\(updates) distinct-date-fixture=\(uniqueDates) all outputs matched")
        print(String(format: "median %.2f → %.2f ms; %.2f×; unchanged-row projections avoided: %d → %d (excluding cold)", baseline,
                     current, baseline / current, rowCount * updates, updates))
    }
}

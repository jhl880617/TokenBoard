import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Projection-only A/B. Uses the same Swift runtime, input and equality oracle for both paths.
@main
struct T3ShellPerformanceChecks {
    static func main() {
        let args = CommandLine.arguments
        let larger = args.contains("--long")
        if let mode = args.first(where: { $0.hasPrefix("--memory-") }) {
            precondition(["--memory-baseline", "--memory-cached",
                          "--memory-warm-baseline", "--memory-warm-cached"].contains(mode))
            run(rowCount: larger ? 8_000 : 2_400, updates: 0, uniqueDates: false,
                memoryMode: (mode.hasSuffix("cached"), mode.contains("-warm-")))
            return
        }
        if args.contains("--snapshots-only") {
            let count = larger ? 8_000 : 2_400
            run(rowCount: count, updates: 0, uniqueDates: true)
            run(rowCount: count, updates: 0, uniqueDates: false)
            return
        }
        for (rows, updates, uniqueDates) in [(2_400, 36, true), (2_400, 36, false)]
            + (larger ? [(8_000, 48, true)] : []) {
            run(rowCount: rows, updates: updates, uniqueDates: uniqueDates)
        }
    }

    private static func run(rowCount: Int, updates: Int, uniqueDates: Bool,
                            memoryMode: (cached: Bool, warm: Bool)? = nil) {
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
        if let memoryMode {
            var cache = T3ShellPresentationCache()
            let value = memoryMode.cached
                ? cache.read(label: "fixture", config: config) { base }
                : T3Mapping.shellPresentation(shell: base, config: config, label: "fixture")
            var updated: T3ShellPresentation?
            if memoryMode.warm {
                var changed = rows[1].objectValue!
                changed["title"] = .string("A single increment")
                rows[1] = .object(changed)
                let input = shell(rows)
                cache.invalidate()
                updated = memoryMode.cached
                    ? cache.read(label: "fixture", config: config) { input }
                    : T3Mapping.shellPresentation(shell: input, config: config, label: "fixture")
                precondition(updated?.byID["thread-1"]?.title == "A single increment")
            }
            withExtendedLifetime((cache, value, updated)) {
                precondition(value.byID.count == rowCount)
                reportMemory(rowCount: rowCount, cached: memoryMode.cached, warm: memoryMode.warm)
            }
            return
        } else if updates == 0 {
            let broadRows: [CodeJSONValue] = rows.enumerated().map { index, row in
                guard !index.isMultiple(of: 5) else { return row }
                var fields = row.objectValue!
                fields["title"] = .string("Updated after a full refresh \(index)")
                fields["runtime"] = .object(["status": .string("running")])
                return .object(fields)
            }
            checkSnapshots(base: base, broad: shell(broadRows), config: config,
                           rowCount: rowCount, uniqueDates: uniqueDates)
            return
        }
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
                requireEqual(reference, revised)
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

    private static func milliseconds(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000 + Double(c.attoseconds) / 1e15
    }

    private static func requireEqual(_ reference: T3ShellPresentation, _ revised: T3ShellPresentation) {
        precondition(reference.byID == revised.byID && reference.activeIDs == revised.activeIDs)
        precondition(reference.status == revised.status && reference.list.sessions == revised.list.sessions)
        precondition(reference.list.projects == revised.list.projects)
        precondition(reference.list.subagentsByParent == revised.list.subagentsByParent)
    }

    private static func checkSnapshots(
        base: CodeJSONValue, broad: CodeJSONValue, config: CodeJSONValue, rowCount: Int, uniqueDates: Bool
    ) {
        var freshFull: [Double] = [], freshCached: [Double] = []
        var broadFull: [Double] = [], broadCached: [Double] = []

        func timed(_ f: () -> T3ShellPresentation) -> (T3ShellPresentation, Double) {
            let start = ContinuousClock.now
            let value = f()
            return (value, milliseconds(start.duration(to: .now)))
        }
        for round in 0..<5 {
            var cache = T3ShellPresentationCache()
            func uncached(_ shell: CodeJSONValue) -> (T3ShellPresentation, Double) {
                timed { T3Mapping.shellPresentation(shell: shell, config: config, label: "fixture") }
            }
            func cached(_ input: CodeJSONValue) -> (T3ShellPresentation, Double) {
                timed {
                    cache.invalidate()
                    return cache.read(label: "fixture", config: config) { input }
                }
            }
            let (plain, withCache) = round.isMultiple(of: 2)
                ? (uncached(base), cached(base)) : { let fresh = cached(base); return (uncached(base), fresh) }()
            requireEqual(plain.0, withCache.0)
            freshFull.append(plain.1); freshCached.append(withCache.1)
            precondition(cache.rowMappingCount == rowCount)
            let (plainBroad, cachedBroad) = round.isMultiple(of: 2)
                ? { let updated = cached(broad); return (uncached(broad), updated) }() : (uncached(broad), cached(broad))
            requireEqual(plainBroad.0, cachedBroad.0)
            broadFull.append(plainBroad.1); broadCached.append(cachedBroad.1)
            precondition(cache.rowMappingCount == rowCount * 2 && cache.cachedRowCount == 0,
                         "most rows changed: use the complete mapper without priming or retaining the memo")
        }
        print("shell snapshots: rows=\(rowCount) distinct-date-fixture=\(uniqueDates) cold + 80% row replacement all matched")
        print(String(format: "median cold %.2f → %.2f ms; broad %.2f → %.2f ms",
                     freshFull.sorted()[2], freshCached.sorted()[2], broadFull.sorted()[2], broadCached.sorted()[2]))
    }

    private static func reportMemory(rowCount: Int, cached: Bool, warm: Bool) {
        var usage = rusage()
        #if canImport(Darwin)
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        let bytes = Double(usage.ru_maxrss)
        #elseif canImport(Glibc)
        guard getrusage(RUSAGE_SELF.rawValue, &usage) == 0 else { return }
        let bytes = Double(usage.ru_maxrss) * 1_024
        #endif
        print(String(format: "shell process peak RSS: rows=%d cache=%@ warm=%@ %.2f MiB (separate fresh process)",
                     rowCount, cached ? "on" : "off", warm ? "yes" : "no", bytes / 1_048_576))
    }

}

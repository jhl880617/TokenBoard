import Foundation

/// Bounded, per-pair scheduling for Code's read-only repository summaries.
struct T3WorkingTreeRefreshPlan {
    private var pending: [String] = []
    private var urgent: [String] = []
    private var running: Set<String> = []
    private var refreshAfterCompletion: Set<String> = []
    private var notBefore: [String: ContinuousClock.Instant] = [:]

    var hasPending: Bool { !pending.isEmpty || !urgent.isEmpty }

    mutating func offer(_ paths: [String], now: ContinuousClock.Instant = .now) {
        pending.removeAll(keepingCapacity: true)
        var seen = Set(urgent)
        for path in paths where !path.isEmpty && !running.contains(path) && seen.insert(path).inserted {
            if let deadline = notBefore[path], deadline > now { continue }
            pending.append(path)
            if pending.count >= 16 { break }
        }
    }

    /// A completed turn may have changed the current worktree even when the cached count is fresh.
    mutating func prioritize(_ path: String) {
        guard !path.isEmpty else { return }
        if running.contains(path) {
            refreshAfterCompletion.insert(path)
            return
        }
        pending.removeAll { $0 == path }
        urgent.removeAll { $0 == path }
        urgent.insert(path, at: 0)
        if urgent.count > 16 { urgent.removeLast() }
    }

    mutating func takeAvailable() -> [String] {
        var next: [String] = []
        while running.count < 4, hasPending {
            let path = !urgent.isEmpty ? urgent.removeFirst() : pending.removeFirst()
            if running.insert(path).inserted { next.append(path) }
        }
        return next
    }

    mutating func finish(
        _ path: String,
        successful: Bool,
        now: ContinuousClock.Instant = .now
    ) {
        guard running.remove(path) != nil else { return }
        notBefore[path] = now + .seconds(successful ? 6 : 2)
        if notBefore.count > 256 { notBefore = notBefore.filter { $0.value > now } }
        if refreshAfterCompletion.remove(path) != nil { prioritize(path) }
    }
}

import Foundation

/// The sequence can jump over events that do not change the visible shell.
/// A sparse patch may never move it past a missing active base row.
struct T3ShellCursor {
    private(set) var sequence: Int?
    private(set) var awaitingSnapshot = false

    mutating func install(_ sequence: Int?) {
        self.sequence = sequence
        awaitingSnapshot = false
    }

    func accepts(_ value: Int?) -> Bool {
        guard !awaitingSnapshot else { return false }
        guard let value else { return true } // plain v2 peers without a replay cursor
        return value >= 0 && sequence.map { value > $0 } != false
    }

    mutating func accept(_ value: Int?) {
        if let value, accepts(value) { sequence = value }
    }

    mutating func requireSnapshot() { awaitingSnapshot = true }
}

enum T3ShellWire {
    static let sparseRequest: CodeJSONValue = .object(["acceptShellDeltas": .bool(true)])
    static let completionRequest: CodeJSONValue = .object([
        "acceptShellDeltas": .bool(true), "requestCompletionMarker": .bool(true),
    ])

    static func isFullSnapshot(_ value: CodeJSONValue) -> Bool {
        guard value.t3String("kind") == "snapshot", value.field("resolvedRepositoryIdentityRoots") == nil
        else { return false }
        let snapshot = value.field("snapshot") ?? value
        return snapshot.field("threads")?.arrayValue != nil || snapshot.field("projects")?.arrayValue != nil
    }

    /// Only the fields present in the patch replace base values; an explicit JSON
    /// null can clear state, e.g. a settled thread's old snooze or approval.
    static func applyPatch(_ patch: CodeJSONValue, base: CodeJSONValue, id: String) -> CodeJSONValue? {
        guard base.t3String("id") == id, var fields = base.objectValue,
              let changes = patch.objectValue, changes["id"] == nil else { return nil }
        for (name, value) in changes { fields[name] = value }
        return .object(fields)
    }
}

/// Exact origin matching is deliberately narrower than the route race's
/// connectivity matching; neither route case-folding nor a renewed token can
/// reuse a replay baseline.
struct T3ShellResumeOrigin: Equatable, Sendable {
    let host: String
    let route: URL
    let credential: Data
}

/// A short-lived, private copy of an authenticated shell. Applying changes here
/// never makes a route live; only the server completion marker or a fresh full
/// snapshot can be handed back to the connection owner.
struct T3ShellReplay: Sendable {
    enum Step: Equatable {
        case waiting
        case resumed(CodeJSONValue)
        case fresh(CodeJSONValue)
        case fullRequired
    }

    private var rows: [String: CodeJSONValue]
    private var archived: [String: CodeJSONValue]
    private var projects: [String: CodeJSONValue]
    private(set) var sequence: Int
    private let anchor: Int
    private var lastItem: CodeJSONValue?
    private var replayItems = 0

    init?(rows: [String: CodeJSONValue], archived: [String: CodeJSONValue],
          projects: [String: CodeJSONValue], sequence: Int) {
        let count = rows.count + archived.count + projects.count
        guard sequence >= 0, count > 0, count <= 4_096 else { return nil }
        self.rows = rows
        self.archived = archived
        self.projects = projects
        self.sequence = sequence
        anchor = sequence
    }

    var request: CodeJSONValue {
        .object(["acceptShellDeltas": .bool(true), "requestCompletionMarker": .bool(true),
                 "afterSequence": .int(sequence)])
    }

    private var synthesizedSnapshot: CodeJSONValue {
        .object(["kind": .string("snapshot"), "snapshot": .object([
            "threads": .array(Array(rows.values)), "archivedThreads": .array(Array(archived.values)),
            "projects": .array(Array(projects.values)), "snapshotSequence": .int(sequence),
        ])])
    }

    mutating func consume(_ value: CodeJSONValue) -> Step {
        let kind = value.t3String("kind")
        if kind == "snapshot", value.field("resolvedRepositoryIdentityRoots") == nil {
            return T3ShellWire.isFullSnapshot(value) ? .fresh(value) : .fullRequired
        }
        if kind == "synchronized" {
            // A marker without a number is how the official peer acknowledges an
            // unchanged cursor. Otherwise the marker must cover every applied item.
            if let raw = value.objectValue?["throughSequence"] {
                guard let through = raw.intValue, through >= sequence else { return .fullRequired }
                sequence = through
            } else if sequence != anchor {
                return .fullRequired
            }
            return .resumed(synthesizedSnapshot)
        }
        replayItems += 1
        guard replayItems <= 192 else { return .fullRequired }
        if kind == "snapshot" { return .waiting } // identity-only enrichment, ignored by the regular shell too
        guard let cursor = value.field("sequence")?.intValue, cursor >= 0 else { return .fullRequired }
        if cursor <= anchor { return .waiting }
        if cursor == sequence { return lastItem == value ? .waiting : .fullRequired }
        guard cursor > sequence else { return .fullRequired }
        switch kind {
        case "cursor":
            break
        case "thread.updated":
            guard let thread = value.field("thread"), let id = thread.t3String("id"),
                  !id.isEmpty, let inArchive = archiveLocation(value) else { return .fullRequired }
            put(thread, for: id, inArchive: inArchive)
        case "thread.patched":
            guard let id = value.t3String("threadId"), !id.isEmpty,
                  let patch = value.field("patch"), let inArchive = archiveLocation(value) else { return .fullRequired }
            let base = inArchive ? (rows[id] ?? archived[id]) : rows[id]
            if inArchive, base == nil {
                // Older archive rows are loaded from their own query on demand.
                break
            }
            guard let base, let thread = T3ShellWire.applyPatch(patch, base: base, id: id) else {
                return .fullRequired
            }
            put(thread, for: id, inArchive: inArchive)
        case "thread.removed":
            guard let id = value.t3String("threadId"), !id.isEmpty else { return .fullRequired }
            rows.removeValue(forKey: id)
            archived.removeValue(forKey: id)
        case "project.updated":
            guard let project = value.field("project"), let id = project.t3String("id"), !id.isEmpty
            else { return .fullRequired }
            projects[id] = project
        case "project.removed":
            guard let id = value.t3String("projectId"), !id.isEmpty else { return .fullRequired }
            projects.removeValue(forKey: id)
        default:
            return .fullRequired
        }
        guard rows.count + archived.count + projects.count <= 4_096 else { return .fullRequired }
        sequence = cursor
        lastItem = value
        return .waiting
    }

    private func archiveLocation(_ value: CodeJSONValue) -> Bool? {
        switch value.t3String("location") {
        case "archive": return true
        case "active": return false
        default: return nil
        }
    }

    private mutating func put(_ row: CodeJSONValue, for id: String, inArchive: Bool) {
        if inArchive {
            rows.removeValue(forKey: id)
            archived[id] = row
        } else {
            archived.removeValue(forKey: id)
            rows[id] = row
        }
    }
}

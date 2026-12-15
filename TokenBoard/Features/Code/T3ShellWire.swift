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

    /// Only the fields present in the patch replace base values; an explicit JSON
    /// null can clear state, e.g. a settled thread's old snooze or approval.
    static func applyPatch(_ patch: CodeJSONValue, base: CodeJSONValue, id: String) -> CodeJSONValue? {
        guard base.t3String("id") == id, var fields = base.objectValue,
              let changes = patch.objectValue, changes["id"] == nil else { return nil }
        for (name, value) in changes { fields[name] = value }
        return .object(fields)
    }
}

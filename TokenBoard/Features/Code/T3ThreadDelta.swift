import Foundation

/// Light-weight reducer for the T3 v2 "text-delta" stream. No delta is safe to
/// append if its base revision/UTF-16 offset doesn't match; resubscribe instead.
enum T3ThreadDelta {
    struct Change {
        let item: CodeJSONValue?
        let chunk: String
        let occurredAt: String
        let done: Bool
    }

    static func apply(
        _ delta: CodeJSONValue,
        messages: inout [String: CodeJSONValue],
        items: inout [String: CodeJSONValue],
        plans: inout [String: CodeJSONValue]
    ) -> Change? {
        guard let id = delta.t3String("id"), let target = delta.t3String("target"),
              let offset = delta.t3Int("offset"), offset >= 0, let chunk = delta.t3String("chunk"),
              let occurredAt = delta.t3String("occurredAt") else { return nil }
        let updatedAt = delta.t3String("updatedAt") ?? occurredAt
        let mirrorUpdatedAt = delta.t3String("mirrorUpdatedAt") ?? updatedAt
        let done = delta.t3Bool("done") == true

        func extendItem(_ previous: CodeJSONValue?, at time: String,
                        expectedKind: String? = nil, relatedKey: String? = nil) -> CodeJSONValue? {
            guard let previous, var value = previous.objectValue, let kind = previous.t3String("type"),
                  ["assistant_message", "reasoning", "proposed_plan"].contains(kind),
                  expectedKind == nil || kind == expectedKind,
                  previous.t3Bool("streaming") == true, previous.t3String("status") == "running" else { return nil }
            if let relatedKey, previous.t3String(relatedKey) != id { return nil }
            let field = kind == "proposed_plan" ? "markdown" : "text"
            guard let text = previous.t3String(field), text.utf16.count == offset else { return nil }
            value[field] = .string(text + chunk)
            value["updatedAt"] = .string(time)
            if done {
                value["completedAt"] = .string(time)
                value["status"] = .string("completed")
                value["streaming"] = .bool(false)
            }
            return .object(value)
        }

        var changedItem: CodeJSONValue?
        switch target {
        case "turn-item":
            guard let item = extendItem(items[id], at: updatedAt) else { return nil }
            changedItem = item
        case "message":
            guard let message = messages[id], var fields = message.objectValue,
                  message.t3Bool("streaming") == true,
                  let text = message.t3String("text"), text.utf16.count == offset else { return nil }
            if let mirror = delta.t3String("mirrorItemId") {
                guard let item = extendItem(items[mirror], at: mirrorUpdatedAt,
                                            expectedKind: "assistant_message", relatedKey: "messageId") else { return nil }
                changedItem = item
            }
            fields["text"] = .string(text + chunk)
            fields["updatedAt"] = .string(updatedAt)
            if done { fields["streaming"] = .bool(false) }
            messages[id] = .object(fields)
        case "plan":
            guard !done, let plan = plans[id], var fields = plan.objectValue,
                  plan.t3String("kind") == "proposed_plan",
                  plan.t3String("status").map({ $0 == "draft" || $0 == "active" }) == true,
                  let text = plan.t3String("markdown"), text.utf16.count == offset else { return nil }
            if let mirror = delta.t3String("mirrorItemId") {
                guard let item = extendItem(items[mirror], at: mirrorUpdatedAt,
                                            expectedKind: "proposed_plan", relatedKey: "planId") else { return nil }
                changedItem = item
            }
            fields["markdown"] = .string(text + chunk)
            plans[id] = .object(fields)
        default:
            return nil
        }
        if let changedItem, let itemID = changedItem.t3String("id") { items[itemID] = changedItem }
        return Change(item: changedItem, chunk: chunk, occurredAt: updatedAt, done: done)
    }
}

/// Merge only missing history rows. An older HTTP response must not replace
/// an already visible item that the live stream has updated in the meantime.
enum T3HistoryMerge {
    static func prepend(_ page: [CodeTimelineItem], to current: [CodeTimelineItem]) -> [CodeTimelineItem] {
        var ids = Set(current.map(\.id))
        let older = page.filter { ids.insert($0.id).inserted }
        guard !older.isEmpty else { return current }
        guard let first = current.first else { return older }
        if let latest = older.last?.ordinal, let oldest = first.ordinal, latest > oldest {
            // Prepend is the normal case. Shared context rows may have ordinal gaps.
            let combined = older + current
            return combined.enumerated().sorted { lhs, rhs in
                let a = lhs.element.ordinal ?? Int.max, b = rhs.element.ordinal ?? Int.max
                return a == b ? lhs.offset < rhs.offset : a < b
            }.map(\.element)
        }
        return older + current
    }
}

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

    private static let legacyItemMetadata = [
        "id", "type", "ordinal", "status", "phase", "delivery", "runId", "messageId",
        "startedAt", "completedAt", "streaming", "textOmitted", "attachments", "mediaSizes", "context",
    ]

    static func legacyItemSuffix(from previous: CodeJSONValue, to current: CodeJSONValue) -> String? {
        // updatedAt normally advances for every token. Keep the bubble's
        // established timestamp, but let changes to its start/end, position,
        // run or attachments go through the full native item event.
        guard legacyItemMetadata.allSatisfy({ previous.field($0) == current.field($0) }),
              let oldText = previous.t3String("text"), let newText = current.t3String("text") else { return nil }
        return appendedSuffix(from: oldText, to: newText)
    }

    /// Old servers may send the full text on every token. Emit a delta
    /// only for a byte-exact append; canonically equivalent rewrites still
    /// need the authoritative replacement. A suffix may extend the preceding
    /// grapheme (a combining mark or emoji joiner) without changing its bytes.
    static func appendedSuffix(from previous: String, to current: String) -> String? {
        let before = previous.utf8, after = current.utf8
        let count = before.count
        guard count > 0, after.count > count else { return nil }
        let matched = before.withContiguousStorageIfAvailable { oldBytes in
            after.withContiguousStorageIfAvailable { newBytes in
                guard let oldStart = oldBytes.baseAddress, let newStart = newBytes.baseAddress else { return false }
                return memcmp(oldStart, newStart, count) == 0
            }
        } ?? nil
        guard matched ?? before.elementsEqual(after.prefix(count)) else { return nil }
        // The prefix was itself a valid String, so count is a scalar boundary.
        return String(decoding: after.dropFirst(count), as: UTF8.self)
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

    /// Keep a locally cached older prefix when a live snapshot only holds the recent tail.
    static func preservingCachedPrefix(
        in current: [CodeTimelineItem], snapshot: [CodeTimelineItem], hasMore: Bool
    ) -> [CodeTimelineItem] {
        guard hasMore, !snapshot.isEmpty, current.count > snapshot.count else { return snapshot }
        let snapshotIDs = Set(snapshot.map(\.id))
        guard let prefixEnd = current.firstIndex(where: { snapshotIDs.contains($0.id) }), prefixEnd > 0 else {
            return snapshot
        }
        return Array(current[..<prefixEnd]) + snapshot
    }
}

/// A T3 async answer is represented by both an answered question card and
/// a user message. Fold only the duplicate in the same run, using the last
/// question in authoritative turn order. An answer starting a new run stays visible.
struct T3AsyncAnswerIndex: Sendable {
    struct Run: Equatable, Sendable {
        // A known nil run can match another nil; a missing association cannot.
        let id: String?
    }

    private static let limit = 4_096
    private static let prefix = "async-answer:"
    private var itemIDsByMessage: [String: Set<String>]? = [:]
    private var links = 0
    var hasAssociations: Bool { itemIDsByMessage?.isEmpty != true }

    static func questionAnswerMessageID(_ row: CodeJSONValue?) -> String? {
        guard row?.t3String("type") == "user_input_request",
              let answer = row?.field("questionAnswer"), let id = answer.t3String("requestId"), !id.isEmpty,
              let values = answer.field("answers")?.objectValue,
              values.values.contains(where: { !$0.isNull }) else { return nil }
        return prefix + id
    }

    static func asyncMessageID(_ id: String?) -> String? {
        guard let id, id.hasPrefix(prefix) else { return nil }
        return id
    }

    static func userTurnMessageID(_ row: CodeJSONValue?) -> String? {
        guard row?.t3String("type") == "user_message" else { return nil }
        return asyncMessageID(row?.t3String("messageId"))
    }

    mutating func replace(itemID: String, previous: CodeJSONValue?, current: CodeJSONValue?) {
        guard itemIDsByMessage != nil else { return }
        let before = Self.questionAnswerMessageID(previous)
        let after = Self.questionAnswerMessageID(current)
        guard before != after else { return }
        if let before, itemIDsByMessage?[before]?.remove(itemID) != nil {
            links -= 1
            if itemIDsByMessage?[before]?.isEmpty == true { itemIDsByMessage?[before] = nil }
        }
        if let after {
            if links == Self.limit {
                itemIDsByMessage = nil
                return
            }
            if itemIDsByMessage?[after, default: []].insert(itemID).inserted == true { links += 1 }
        }
    }

    func bindings(for messageIDs: Set<String>, items: [String: CodeJSONValue], order: [String]) -> [String: Run] {
        guard !messageIDs.isEmpty else { return [:] }
        var result: [String: Run] = [:]
        var unresolved: Set<String> = []
        if let index = itemIDsByMessage {
            for messageID in messageIDs {
                guard let itemIDs = index[messageID] else { continue }
                if itemIDs.count == 1, let itemID = itemIDs.first, let item = items[itemID],
                   Self.questionAnswerMessageID(item) == messageID {
                    result[messageID] = Run(id: item.t3String("runId"))
                } else {
                    unresolved.insert(messageID)
                }
            }
        } else {
            unresolved = messageIDs
        }
        // One pass for all ambiguous links or the memory-cap fallback, not
        // one full scan per answer. Reverse traversal finds the last row.
        if !unresolved.isEmpty {
            for itemID in order.reversed() {
                guard let item = items[itemID], let id = Self.questionAnswerMessageID(item),
                      unresolved.remove(id) != nil else { continue }
                result[id] = Run(id: item.t3String("runId"))
                if unresolved.isEmpty { break }
            }
        }
        return result
    }
}

/// Keeps accepted turn items ordered by the protocol ordinal. Existing items win
/// over paginated history, which might have been produced before a live edit.
enum T3TurnItemOrder {
    static func ordinal(_ value: CodeJSONValue?) -> Int { value?.t3Int("ordinal") ?? Int.max }

    static func snapshot(
        _ values: [CodeJSONValue], items: inout [String: CodeJSONValue], order: inout [String]
    ) {
        items.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
        for value in values {
            guard let id = value.t3String("id") else { continue }
            if items[id] == nil { order.append(id) }
            items[id] = value
        }
        order = order.enumerated().sorted { lhs, rhs in
            let a = ordinal(items[lhs.element]), b = ordinal(items[rhs.element])
            return a == b ? lhs.offset < rhs.offset : a < b
        }.map(\.element)
    }

    static func upsert(
        _ value: CodeJSONValue, items: inout [String: CodeJSONValue], order: inout [String]
    ) {
        guard let id = value.t3String("id") else { return }
        let old = items.updateValue(value, forKey: id)
        let next = ordinal(value)
        if let old {
            guard ordinal(old) != next else { return }
            if let index = order.firstIndex(of: id) { order.remove(at: index) }
        }
        if let last = order.last, ordinal(items[last]) > next {
            var lo = 0, hi = order.count
            while lo < hi {
                let mid = lo + (hi - lo) / 2
                if ordinal(items[order[mid]]) <= next { lo = mid + 1 } else { hi = mid }
            }
            order.insert(id, at: lo)
        } else {
            order.append(id)
        }
    }

    /// One stable sort of the incoming page and a linear merge; equal ordinals
    /// keep already-visible rows before new page rows.
    @discardableResult
    static func mergePage(
        _ values: [CodeJSONValue], items: inout [String: CodeJSONValue], order: inout [String]
    ) -> Set<String> {
        var incoming: [(id: String, rank: Int, offset: Int)] = []
        for value in values {
            guard let id = value.t3String("id"), items[id] == nil else { continue }
            incoming.append((id, ordinal(value), incoming.count))
            items[id] = value
        }
        guard !incoming.isEmpty else { return [] }
        incoming.sort { lhs, rhs in lhs.rank == rhs.rank ? lhs.offset < rhs.offset : lhs.rank < rhs.rank }
        var merged: [String] = []
        merged.reserveCapacity(order.count + incoming.count)
        var left = 0, right = 0
        while left < order.count, right < incoming.count {
            if ordinal(items[order[left]]) <= incoming[right].rank {
                merged.append(order[left]); left += 1
            } else {
                merged.append(incoming[right].id); right += 1
            }
        }
        merged.append(contentsOf: order[left...])
        merged.append(contentsOf: incoming[right...].map(\.id))
        order = merged
        return Set(incoming.map(\.id))
    }
}

/// Prepends the settled prefix without recomputing presentation for the current
/// conversation. A live tail may change while the older page is being prepared.
struct T3PreparedHistory {
    private let pageIDs: [String]
    private let prefix: [CodeTimelineItem]
    private let prefixGroups: [CodeTimelineGroup]
    private let originalHead: CodeTimelineGroup?
    private let joinedHead: CodeTimelineGroup?
    private let fallback: (items: [CodeTimelineItem], groups: [CodeTimelineGroup])?

    init(page: [CodeTimelineItem], current: [CodeTimelineItem], head: CodeTimelineGroup?) {
        pageIDs = page.map(\.id)
        var seen = Set(current.map(\.id))
        prefix = page.filter { seen.insert($0.id).inserted }
        if let latest = prefix.last?.ordinal, let first = current.first?.ordinal, latest > first {
            let full = T3HistoryMerge.prepend(prefix, to: current)
            fallback = (full, CodeTimelineGroup.build(from: full))
            prefixGroups = []
            originalHead = nil
            joinedHead = nil
        } else {
            fallback = nil
            prefixGroups = CodeTimelineGroup.build(from: prefix)
            if let ending = prefixGroups.last, ending.isResponse, let head, head.isResponse {
                originalHead = head
                joinedHead = CodeTimelineGroup.summarize(ending.items + head.items)
            } else {
                originalHead = nil
                joinedHead = nil
            }
        }
    }

    enum Application {
        case unchanged
        case ready([CodeTimelineItem], [CodeTimelineGroup])
        case needsPreparation
    }

    func apply(
        current: [CodeTimelineItem],
        groups: [CodeTimelineGroup],
        index: CodeTimelineGroupIndex,
        revisionUnchanged: Bool
    ) -> Application {
        if let fallback {
            return revisionUnchanged ? .ready(fallback.items, fallback.groups) : .needsPreparation
        }
        if prefix.isEmpty {
            if revisionUnchanged || pageIDs.allSatisfy({ index.offset(for: $0) != nil }) {
                return .unchanged
            }
            return .needsPreparation
        }
        if !revisionUnchanged,
           prefix.contains(where: { index.offset(for: $0.id) != nil }) {
            return .needsPreparation
        }
        if let latest = prefix.last?.ordinal, let first = current.first?.ordinal, latest > first {
            return .needsPreparation
        }
        switch (prefixGroups.last?.isResponse == true, groups.first) {
        case (true, let head?) where head.isResponse:
            guard let originalHead, var joinedHead else { return .needsPreparation }
            if head != originalHead {
                guard head.items.count == originalHead.items.count,
                      zip(originalHead.items, head.items).allSatisfy({ CodeTimelineGroupIndex.sameSummaryInputs($0.0, $0.1) })
                else { return .needsPreparation }
                // Normally only the outer tail is streaming. Even when all visible
                // items share the boundary response, text chunks can reuse its summary.
                let preservedCount = joinedHead.items.count - originalHead.items.count
                joinedHead.items = joinedHead.items.prefix(preservedCount) + head.items
            }
            return .ready(prefix + current, prefixGroups.dropLast() + [joinedHead] + groups.dropFirst())
        default:
            return .ready(prefix + current, prefixGroups + groups)
        }
    }
}

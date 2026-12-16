import Foundation

/// Only a user-selected action is sent. Retain the receipt identity on
/// transport failure; never retry approvals automatically after reconnect.
struct T3RuntimeReplyBook: Sendable {
    struct Key: Hashable, Sendable {
        let threadID: String
        let requestID: String
    }

    enum Begin {
        case send(String)
        case alreadyAccepted
        case inFlight
        case conflictingUnconfirmedReply
    }

    private enum Phase { case inFlight, unconfirmed, accepted }
    private struct Attempt: Sendable {
        let payload: CodeJSONValue
        let commandID: String
        var phase: Phase
    }

    private var attempts: [Key: Attempt] = [:]
    private var completionOrder: [Key] = []

    mutating func begin(_ key: Key, payload: CodeJSONValue) -> Begin {
        if var previous = attempts[key] {
            switch previous.phase {
            case .accepted: return .alreadyAccepted
            case .inFlight: return .inFlight
            case .unconfirmed:
                guard previous.payload == payload else { return .conflictingUnconfirmedReply }
                previous.phase = .inFlight
                attempts[key] = previous
                return .send(previous.commandID)
            }
        }
        let id = UUID().uuidString
        attempts[key] = Attempt(payload: payload, commandID: id, phase: .inFlight)
        return .send(id)
    }

    mutating func accepted(_ key: Key, commandID: String) {
        guard var attempt = attempts[key], attempt.commandID == commandID else { return }
        attempt.phase = .accepted
        attempts[key] = attempt
        completionOrder.append(key)
        if completionOrder.count > 128 { attempts[completionOrder.removeFirst()] = nil }
    }

    mutating func failed(_ key: Key, commandID: String, ambiguous: Bool) {
        guard var attempt = attempts[key], attempt.commandID == commandID else { return }
        if ambiguous {
            attempt.phase = .unconfirmed
            attempts[key] = attempt
        } else {
            attempts[key] = nil
        }
    }

    mutating func removeResolved(_ key: Key) {
        // Do not lose the identity of an in-flight response before its RPC returns.
        guard attempts[key]?.phase != .inFlight else { return }
        attempts[key] = nil
        completionOrder.removeAll { $0 == key }
    }

    static func encodedAnswers(_ answers: [String: [String]], questions: [CodeQuestion]) -> CodeJSONValue? {
        let ids = Set(questions.map(\.id))
        guard !questions.isEmpty, ids.count == questions.count, Set(answers.keys).isSubset(of: ids) else { return nil }
        var payload: [String: CodeJSONValue] = [:]
        for question in questions {
            let values = (answers[question.id] ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if values.isEmpty {
                if question.required { return nil }
                continue
            }
            guard Set(values).count == values.count,
                  question.multiSelect || values.count == 1,
                  !question.multiSelect || values.count >= question.minSelections else { return nil }
            if !question.allowCustomAnswer {
                let choices = Set(question.options.map(\.value))
                guard Set(values).isSubset(of: choices) else { return nil }
            }
            payload[question.id] = values.count == 1 ? .string(values[0]) : .array(values.map(CodeJSONValue.string))
        }
        return .object(payload)
    }
}

/// The server links approval/question turn items to runtime requests by requestId.
/// On duplicate relations or an oversized index, consult the live canonical
/// items using the same iteration rule as the original full projection.
struct T3RuntimeItemIndex {
    private static let limit = 4_096
    private var itemsByRequest: [String: Set<String>]? = [:]
    private var indexedLinks = 0

    mutating func reset() { self = Self() }

    mutating func replace(id: String, previous: CodeJSONValue?, current: CodeJSONValue?) {
        guard itemsByRequest != nil else { return }
        let old = previous?.t3String("requestId")
        let new = current?.t3String("requestId")
        guard old != new else { return }

        if let old, itemsByRequest?[old]?.remove(id) != nil {
            indexedLinks -= 1
            if itemsByRequest?[old]?.isEmpty == true { itemsByRequest?[old] = nil }
        }
        if let new {
            if indexedLinks == Self.limit {
                itemsByRequest = nil
                indexedLinks = 0
                return
            }
            if itemsByRequest?[new, default: []].insert(id).inserted == true { indexedLinks += 1 }
        }
    }

    func items(for requestIDs: Set<String>, in liveItems: [String: CodeJSONValue]) -> [String: CodeJSONValue] {
        guard !requestIDs.isEmpty else { return [:] }
        var result: [String: CodeJSONValue] = [:]
        var fallback: Set<String> = []
        if let index = itemsByRequest {
            for requestID in requestIDs {
                guard let linked = index[requestID] else { continue }
                if linked.count == 1, let id = linked.first,
                   let row = liveItems[id], row.t3String("requestId") == requestID {
                    result[requestID] = row
                } else {
                    fallback.insert(requestID)
                }
            }
        } else {
            fallback = requestIDs
        }
        if !fallback.isEmpty {
            // One canonical scan for the whole batch, even at the index cap or
            // when multiple requests have ambiguous links. Last in the live
            // dictionary's iteration order wins, just as in the old mapper.
            for item in liveItems.values {
                if let id = item.t3String("requestId"), fallback.contains(id) { result[id] = item }
            }
        }
        return result
    }
}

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

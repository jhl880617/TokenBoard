import Foundation

/// 续聊副本和发给模型的上下文使用相同的正文，不沿用原会话的消息 ID 或附件。
struct ChatChannelContinuation {
    static let limit = 20
    let isCopy: Bool
    let existingID: String?
    let newID: String?

    init(sessionID: String?, direct: Bool, incognito: Bool, restoring: String? = nil) {
        isCopy = Self.needsCopy(sessionID: sessionID, direct: direct, incognito: incognito)
        existingID = incognito || isCopy || restoring != nil ? nil : sessionID
        newID = !incognito && existingID == nil
            ? (restoring ?? (direct ? "direct-" : "") + UUID().uuidString.lowercased())
            : nil
    }

    static func needsCopy(sessionID: String?, direct: Bool, incognito: Bool) -> Bool {
        guard !incognito, let sessionID else { return false }
        return sessionID.hasPrefix("direct-") != direct
    }

    static func copyText(_ messages: [ClaudeChatMessage]) -> [ClaudeChatMessage] {
        messages.reversed().lazy.filter {
            !$0.isStreaming && $0.errorMessage == nil && !$0.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.prefix(limit).reversed().map {
            ClaudeChatMessage(role: $0.role, content: $0.content, createdAt: $0.createdAt)
        }
    }

    /// 首次提交未获确认时，最后一个用户问题之前的文字才是随副本带入的历史。
    static func pendingSubmission(_ messages: [ClaudeChatMessage]) -> (history: [ClaudeChatMessage], user: ClaudeChatMessage)? {
        guard let index = messages.lastIndex(where: { $0.role == .user }) else { return nil }
        return (Array(messages[..<index].suffix(limit)), messages[index])
    }
}

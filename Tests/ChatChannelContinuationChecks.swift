import Foundation

@main
struct ChatChannelContinuationChecks {
    static func main() throws {
        for direct in [false, true] {
            let source = direct ? "gateway" : "direct-original"
            let copy = ChatChannelContinuation(sessionID: source, direct: direct, incognito: false)
            guard let id = copy.newID else { preconditionFailure("缺少续聊副本") }
            precondition(copy.isCopy && copy.existingID == nil && id != source)
            precondition(id.hasPrefix("direct-") == direct)
            if !direct { precondition(UUID(uuidString: id) != nil) }
            let next = ChatChannelContinuation(sessionID: id, direct: direct, incognito: false)
            precondition(!next.isCopy && next.existingID == id && next.newID == nil)
            let hidden = ChatChannelContinuation(sessionID: source, direct: direct, incognito: true)
            precondition(!hidden.isCopy && hidden.newID == nil && hidden.existingID == nil)
        }

        let file = ClaudeChatAttachment(kind: .file, name: "示例", mimeType: "text/plain", sizeBytes: 10)
        var original = (0..<24).map { index in
            ClaudeChatMessage(id: "old-\(index)", role: index.isMultiple(of: 2) ? .user : .assistant,
                              content: "正文\(index)", thinking: "思考过程", attachments: [file])
        }
        original[4].remoteID = "remote"
        original.append(ClaudeChatMessage(role: .assistant, content: "错误", errorMessage: "未成功"))
        original.append(ClaudeChatMessage(role: .user, content: " ", attachments: [file]))
        original.append(ClaudeChatMessage(role: .assistant, content: "生成中", isStreaming: true))
        let copy = ChatChannelContinuation.copyText(original)
        precondition(copy.count == 20 && copy.map(\.content) == original[4..<24].map(\.content))
        precondition(copy.allSatisfy { $0.remoteID == nil && $0.thinking.isEmpty && $0.resolvedAttachments.isEmpty })
        precondition(Set(copy.map(\.id)).isDisjoint(with: original.map(\.id)))
        precondition(original[4].remoteID == "remote" && original[4].resolvedAttachments == [file])

        // 模拟缓存重开后，网关确认首次提交未到达。重发最后的问题，并复用副本标识。
        let user = ClaudeChatMessage(role: .user, content: "新的问题")
        let saved = copy + [user, ClaudeChatMessage(role: .assistant, content: "", isStreaming: true)]
        let reopened = try JSONDecoder().decode([ClaudeChatMessage].self, from: JSONEncoder().encode(saved))
        let retry = ChatChannelContinuation.pendingSubmission(reopened)
        precondition(retry?.user.id == user.id && retry?.history.map(\.id) == copy.map(\.id))
        let restored = ChatChannelContinuation(sessionID: "pending", direct: false, incognito: false, restoring: "pending")
        precondition(!restored.isCopy && restored.newID == "pending" && restored.existingID == nil)
        print("双向续聊、同通道复用、无痕、正文筛选、缓存重开与首次提交恢复通过。")
    }
}

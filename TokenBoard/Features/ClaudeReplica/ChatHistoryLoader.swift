/// 打开会话、回到前台和恢复串流都可能读取同一会话。只有最新一次读取可以回写。
@MainActor
final class ChatHistoryLoader {
    private var revision: UInt64 = 0

    func invalidate() {
        revision &+= 1
    }

    func load<History: Sendable>(
        _ read: @MainActor () async throws -> History
    ) async -> Result<History, Error>? {
        guard !Task.isCancelled else { return nil }
        revision &+= 1
        let request = revision
        let result: Result<History, Error>
        do {
            result = .success(try await read())
        } catch {
            result = .failure(error)
        }
        // 前台同步由场景任务发起，切换会话或发送消息时该任务可能仍在运行。
        guard !Task.isCancelled, request == revision else { return nil }
        return result
    }
}

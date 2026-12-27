@main
@MainActor
struct ChatHistoryLoaderChecks {
    private enum GatewayError: Error { case missingSession, offline }

    // 用手动放行的响应模拟慢网关，确保请求已发出且能无视任务取消继续返回。
    private static func pendingRead(_ loader: ChatHistoryLoader) async
        -> (Task<Result<String, Error>?, Never>, CheckedContinuation<String, Error>) {
        let (started, signal) = AsyncStream<CheckedContinuation<String, Error>>.makeStream()
        let task = Task {
            await loader.load {
                try await withCheckedThrowingContinuation { continuation in
                    signal.yield(continuation)
                    signal.finish()
                }
            }
        }
        var iterator = started.makeAsyncIterator()
        return (task, await iterator.next()!)
    }

    static func main() async throws {
        let loader = ChatHistoryLoader()

        // 已显示缓存并发出新消息。即使前台同步任务未取消，旧历史也不能回写。
        let (foreground, oldHistory) = await pendingRead(loader)
        loader.invalidate()
        oldHistory.resume(returning: "发送前的历史")
        let stale = await foreground.value
        precondition(stale == nil)

        // 来回切换同一会话，新响应先到，旧的首次提交恢复信号不能触发重发。
        let (firstVisit, missing) = await pendingRead(loader)
        let (secondVisit, latest) = await pendingRead(loader)
        latest.resume(returning: "正在生成")
        let fresh = try await secondVisit.value?.get()
        precondition(fresh == "正在生成")
        missing.resume(throwing: GatewayError.missingSession)
        let staleError = await firstVisit.value
        precondition(staleError == nil)

        // 当前串流被替换后，旧订阅的 404 补读不能覆盖新订阅。
        let (recovery, snapshot) = await pendingRead(loader)
        recovery.cancel()
        snapshot.resume(returning: "已过期的运行状态")
        let cancelled = await recovery.value
        precondition(cancelled == nil)

        // 有效的首次提交恢复信号和普通加载失败都应交给调用方。
        for error in [GatewayError.missingSession, .offline] {
            let (read, response) = await pendingRead(loader)
            response.resume(throwing: error)
            guard case .failure(let received as GatewayError)? = await read.value else {
                preconditionFailure("当前读取的错误未返回")
            }
            precondition(received == error)
        }
        print("Chat 历史读取检查通过")
    }
}

import Foundation

@main
struct ChatCacheRestoreChecks {
    static func main() async throws {
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent("chat-restore-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("sample.json")
        let fresh = try await ClaudeChatLocalCache.load(from: file)
        precondition(fresh.sessions.isEmpty)
        let invalid = Data("不完整".utf8)
        try invalid.write(to: file)
        do {
            _ = try await ClaudeChatLocalCache.load(from: file)
            preconditionFailure("解码失败不能当作空缓存")
        } catch is DecodingError {}
        let preserved = try Data(contentsOf: file)
        precondition(preserved == invalid)
        try await checkMerge(file: file)
        try await measure(file: file)
    }

    private static func checkMerge(file: URL) async throws {
        let archived = ClaudeChatSession(id: "direct-old", title: "离线历史")
        let oldMessage = ClaudeChatMessage(role: .user, content: "保留")
        let oldProject = ClaudeChatProject(id: "old", title: "旧项目", updatedAt: .now)
        let received = ClaudeChatSession(id: "saved", title: "网关已确认")
        let pending = ClaudeChatSession(id: "pending", title: "等待网关确认")
        let newest = ClaudeChatSession(id: "direct-new", title: "读取时创建")
        let currentMessage = ClaudeChatMessage(role: .user, content: "刚发送")
        let project = ClaudeChatProject(id: "new", title: "新项目", updatedAt: .now)
        var cached = ClaudeChatCachePayload(
            sessions: [archived, ClaudeChatSession(id: received.id, title: "旧标题")],
            messagesBySession: [archived.id: [oldMessage], received.id: [oldMessage]],
            sessionOptions: [archived.id: ClaudeSessionOptions(isPinned: true, projectID: oldProject.id)],
            projects: [oldProject],
            pendingFirstSessionIds: [received.id],
            personalProfile: ClaudePersonalProfile(nickname: "已过期")
        )
        let live = ClaudeChatCachePayload(
            sessions: [newest, pending, received],
            messagesBySession: [newest.id: [currentMessage], received.id: [currentMessage], pending.id: [currentMessage]],
            sessionOptions: [newest.id: ClaudeSessionOptions(projectID: project.id)],
            projects: [project],
            pendingFirstSessionIds: [pending.id],
            personalProfile: ClaudePersonalProfile(nickname: "当前资料")
        )
        cached.mergeNewer(live)
        ClaudeChatLocalCache.save(cached, to: file)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            if let loaded = try? await ClaudeChatLocalCache.load(from: file) {
                precondition(loaded.sessions.map(\.id) == [newest.id, pending.id, received.id, archived.id])
                precondition(loaded.sessions[2].title == received.title)
                precondition(loaded.messagesBySession[archived.id]?.first?.content == "保留")
                precondition(loaded.messagesBySession[received.id]?.first?.content == "刚发送")
                precondition(loaded.pendingFirstSessionIds == [pending.id])
                precondition(loaded.messagesBySession[pending.id]?.first?.id == currentMessage.id)
                precondition(loaded.projects?.map(\.id) == [project.id, oldProject.id])
                precondition(loaded.sessionOptions?[archived.id]?.isPinned == true)
                precondition(loaded.sessionOptions?[newest.id]?.projectID == project.id)
                precondition(loaded.personalProfile?.nickname == "当前资料")
                // 清空需撤销旧快照的延迟写入，且项目和资料在替换后依然可用。
                ClaudeChatLocalCache.save(cached, to: file)
                let cleared = ClaudeChatCachePayload(projects: loaded.projects, personalProfile: loaded.personalProfile)
                ClaudeChatLocalCache.save(cleared, to: file, immediately: true)
                let immediate = try await ClaudeChatLocalCache.load(from: file)
                precondition(immediate.sessions.isEmpty && immediate.messagesBySession.isEmpty)
                try await Task.sleep(for: .milliseconds(300))
                let final = try await ClaudeChatLocalCache.load(from: file)
                precondition(final.sessions.isEmpty && final.projects?.count == 2)
                precondition(final.personalProfile?.nickname == "当前资料")
                return
            }
        }
        preconditionFailure("合并后的历史没有正常保存")
    }

    @MainActor private static func measure(file: URL) async throws {
        let sessions = (0..<50).map { ClaudeChatSession(id: "direct-\($0)", title: "示例") }
        let entries = (0..<120).map { index in
            ClaudeChatMessage(role: index.isMultiple(of: 2) ? .user : .assistant,
                              content: String(repeating: "演示消息", count: 30))
        }
        let payload = ClaudeChatCachePayload(sessions: sessions,
            messagesBySession: Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, entries) }))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(payload).write(to: file, options: .atomic)

        let queue = DispatchQueue(label: "baseline", qos: .utility)
        let clock = ContinuousClock()
        var before: [Duration] = [], yielded: [Duration] = [], complete: [Duration] = []
        for _ in 0..<5 {
            let start = clock.now
            let sync = try queue.sync {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                return try decoder.decode(ClaudeChatCachePayload.self, from: Data(contentsOf: file))
            }
            before.append(start.duration(to: clock.now))
            let (signal, started) = AsyncStream<Void>.makeStream()
            let next = clock.now
            let read = Task { @MainActor in
                started.finish()
                return try await ClaudeChatLocalCache.load(from: file)
            }
            // 同一主线程上的后续任务只有在读取主动让出执行权时才能运行。
            for await _ in signal {}
            yielded.append(next.duration(to: clock.now))
            let loaded = try await read.value
            complete.append(next.duration(to: clock.now))
            precondition(loaded.sessions.count == sync.sessions.count)
            precondition(loaded.messagesBySession.values.reduce(0) { $0 + $1.count } == 6_000)
        }
        print("50 个会话、6000 条消息，5 轮中位数，原同步读取 \(before.sorted()[2])，异步让出主线程 \(yielded.sorted()[2])，读完 \(complete.sorted()[2])")
    }
}

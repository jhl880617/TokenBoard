import Foundation

enum ClaudeDateParser {
    static func parse(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
}

@main
struct T3NightChecks {
    // 固定数据比较旧的同步读取和新的异步提交开销。无真实主机或账户数据。
    @MainActor static func main() async throws {
        let host = CodeDiskCache(host: "host-a")
        precondition(host.scope == CodeDiskCache(host: "host-a").scope)
        precondition(host.scope != CodeDiskCache(host: "host-b").scope)
        let chat = try String(contentsOfFile: "TokenBoard/Features/ClaudeReplica/DirectChatService.swift", encoding: .utf8)
        let health = chat.components(separatedBy: "static func health(")[1].components(separatedBy: "static func generateTitle(")[0]
        precondition(health.contains("request.httpMethod = \"GET\""))
        precondition(!health.contains("Completion") && !health.contains("\"POST\""))
        let sample = CodeSessionSummary(id: "sample", engine: "test", cwd: "/", projectName: "示例",
            title: "测试", createdAt: "", updatedAt: "", messageCount: 24, running: false,
            awaitingApproval: false, activeClients: 0, clientKinds: [], gitAdded: 0, gitRemoved: 0, preview: "摘要")
        let index = CodeCachedIndexSnapshot(sessions: Array(repeating: sample, count: 500), projects: [],
            archivedSessions: [], scheduledTasks: [], savedAt: .now)
        let path = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try JSONEncoder().encode(index).write(to: path)
        defer { try? FileManager.default.removeItem(at: path) }
        let items = (0..<1200).map { i in
            CodeTimelineItem(id: String(i), role: i.isMultiple(of: 2) ? "user" : "assistant",
                text: "这是测试回复", thinking: "", sourceClient: "test", timestamp: "")
        }
        var before = [Double](), after = [Double](), readTotal = [Double]()
        var rebuild = [Double](), reuse = [Double]()
        for _ in 0..<5 {
            let start = DispatchTime.now().uptimeNanoseconds
            let old = try JSONDecoder().decode(CodeCachedIndexSnapshot.self, from: Data(contentsOf: path))
            before.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000)
            let submit = DispatchTime.now().uptimeNanoseconds
            let task = Task.detached(priority: .utility) {
                try JSONDecoder().decode(CodeCachedIndexSnapshot.self, from: Data(contentsOf: path))
            }
            after.append(Double(DispatchTime.now().uptimeNanoseconds - submit) / 1_000_000_000)
            let result = try await task.value
            readTotal.append(Double(DispatchTime.now().uptimeNanoseconds - submit) / 1_000_000_000)
            precondition(result.sessions == old.sessions)
            let tail = Array(items.suffix(500))
            let begin = DispatchTime.now().uptimeNanoseconds
            let previous = CodeTimelineGroup.build(from: tail)
            rebuild.append(Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000_000)
            let prepared = await Task.detached { CodeTimelineGroup.build(from: Array(items.suffix(500))) }.value
            let cache = ["test": prepared]
            let lookup = DispatchTime.now().uptimeNanoseconds
            let current = cache["test"]
            reuse.append(Double(DispatchTime.now().uptimeNanoseconds - lookup) / 1_000_000_000)
            precondition(previous == current)
        }
        for (name, values) in [("同步读索引", before), ("异步提交", after), ("异步读取全程", readTotal),
                               ("重新分组", rebuild), ("预分组命中", reuse)] {
            print(name, String(format: "%.4f 毫秒", values.sorted()[2] * 1000))
        }
        print("主机隔离、Chat 健康检查源码约束、模拟索引与长会话结果一致")
    }
}

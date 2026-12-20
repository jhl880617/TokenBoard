import Foundation

// 独立编译时只使用本机模拟线路，不读写真实配对信息。
enum ClaudeDateParser {
    static func parse(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
}
enum ConnectionSettings {
    static func routeLabel(for url: String) -> String { url }
}
struct T3Route: Equatable, Sendable {
    enum Origin { case discovered }
    let url: String
    let origin: Origin
    var isLAN: Bool { false }
}
enum T3Settings {
    static let isConfigured = true
    static let label = "测试"
    static let environmentId = "fixture"
    static let baseURLText = ""
    static let candidateURLs = CommandLine.arguments.dropFirst(2).map { "http://127.0.0.1:" + $0 }
    static let routes = candidateURLs.map { T3Route(url: $0, origin: .discovered) }
    static var scopes: [String] = []
    static var lastGoodURL: String?
    static var fixtureToken = "test"
    static func token() throws -> String { fixtureToken }
    static func sameRoute(_ a: String?, _ b: String?) -> Bool { a == b }
    static func saveRoutes(_ routes: [String]) {}
    static func saveServerVersion(_ version: String) {}
}

/// Keeps the non-leading candidate before its ticket until normal task-group cancellation.
private actor RouteHedgeProbe {
    private(set) var cancelled: [String] = []

    func wait(for route: String) async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        for await _ in stream {}
        if Task.isCancelled { cancelled.append(route) }
        try Task.checkCancellation()
    }
}

@main
struct T3ReconnectChecks {
    static func main() async throws {
        let backend = T3CodeBackend.shared
        let mode = CommandLine.arguments[1]
        if mode == "race" || mode == "raceLate" {
            // Use a fixed RTT *sample* when recording a winner. Actual HTTP/WS,
            // route ranking, and production delays in raceLate still run.
            let fixtureSample = 0.10
            await backend.configureRouteRaceFixture(measuredLatency: fixtureSample)
            let start = ContinuousClock.now
            let result = await backend.reconnect()
            let elapsed = start.duration(to: .now)
            precondition(result.isConnected && result.activeURL == T3Settings.candidateURLs.last)
            precondition(elapsed < .seconds(2))
            print("首选线路不返回列表，备用线路恢复耗时", elapsed)
            // 清除全局最近成功地址，验证内存里的线路质量排序能独立生效。
            T3Settings.lastGoodURL = nil
            if mode == "race" {
                // This scenario is about cancelling a not-yet-started hedge, not
                // how many milliseconds the runner takes to finish a handshake.
                let probe = RouteHedgeProbe()
                await backend.configureRouteRaceFixture(measuredLatency: fixtureSample) {
                    try await probe.wait(for: $0)
                }
                let again = await backend.reconnect()
                let cancelled = await probe.cancelled
                precondition(again.isConnected && again.activeURL == T3Settings.candidateURLs.last)
                precondition(cancelled == Array(T3Settings.candidateURLs.prefix(1)))
                print("已学到备用线路优先；首快照确认后取消未开始的原线路")
            } else {
                // Python withholds the preferred route's ticket until the real
                // hedge issues its own request. Both may race, but the stalled
                // route must never be installed as the winning connection.
                let again = await backend.reconnect()
                precondition(again.isConnected && again.activeURL == T3Settings.candidateURLs.last)
                print("备线晚于原定竞速窗：允许并发探测，仍等备线首份列表")
            }
            return
        }
        if mode == "handover" {
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            try await Task.sleep(for: .milliseconds(150))
            let start = ContinuousClock.now
            let change = Task {
                await backend.handleNetworkPathChange(signature: "模拟蜂窝", satisfied: true, cellularOnly: true)
            }
            try await Task.sleep(for: .milliseconds(50))
            let during = await backend.connectionSnapshot()
            precondition(during.isConnected)
            await change.value
            let after = await backend.connectionSnapshot()
            precondition(after.isConnected && start.duration(to: .now) < .seconds(1))
            print("旧线路失去响应，切网耗时", start.duration(to: .now))
            await backend.handleNetworkPathChange(signature: "模拟离线", satisfied: false, cellularOnly: false)
            // No interface is a distinct state from a stopped/unpaired T3 host.
            // The app uses it to show "无网络" instead of probing the Mac gateway.
            let offline = await backend.currentLinkPhase()
            precondition(offline == .noNetwork)
            let disconnected = await backend.connectionSnapshot()
            precondition(!disconnected.isConnected && disconnected.activeURL == nil)
            precondition(disconnected.routes.allSatisfy { !$0.isActive })
            do {
                _ = try await backend.fetchUsageSummary(payload: .object([:]))
                preconditionFailure("T3 must not issue requests without a network path")
            } catch T3CodeError.disconnected {
                // Expected: the fixture's total ticket count also checks no extra dial.
            }
            await backend.handleNetworkPathChange(signature: "模拟无线", satisfied: true, cellularOnly: false)
            let online = await backend.connectionSnapshot()
            precondition(online.isConnected && online.activeURL == T3Settings.candidateURLs.first)
            return
        }
        if mode == "threadTimeout" {
            await backend.focusThread("focused")
            let result = await backend.reconnect()
            precondition(result.isConnected)
            let (detail, _) = try await backend.getSessionDetail(id: "focused", withResources: false)
            precondition(detail.session.id == "focused")
            print("会话首份数据超时后单独恢复通过")
            return
        }
        if mode == "inflight" {
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            let pending = Task { try await backend.fetchUsageSummary(payload: .object([:])) }
            try await Task.sleep(for: .milliseconds(120))
            await backend.handleNetworkPathChange(signature: "模拟蜂窝", satisfied: true, cellularOnly: true)
            let value = try await pending.value
            precondition(value.t3String("result") == "ok")
            print("切网保留在途请求通过")
            return
        }
        if mode.hasPrefix("warmShell") {
            let phases = backend.observeLinkPhase()
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            let before = await backend.currentCachedShellSnapshot()?.presentation.byID["focused"]
            precondition(before?.title == "Original")
            if mode == "warmShellCredential" { T3Settings.fixtureToken = "renewed-token" }
            let drop = try await backend.fetchUsageSummary(payload: .object([:]))
            precondition(drop.t3String("result") == "drop")
            // The server withholds its marker even after a valid replayed row.
            // Neither that row nor a cache hit can report the second connection live.
            if ["warmShellReplay", "warmShellUnchanged", "warmShellNoReceipt"].contains(mode) {
                for await phase in phases {
                    if case .reconnecting = phase { break }
                }
                try await Task.sleep(for: .milliseconds(130))
                let inReplay = await backend.currentLinkPhase()
                let early = await backend.currentCachedShellSnapshot()
                precondition(!inReplay.isConnected && early == nil)
            }
            let deadline = ContinuousClock.now + .seconds(6)
            while ContinuousClock.now < deadline {
                let phase = await backend.currentLinkPhase()
                let snapshot = await backend.currentCachedShellSnapshot()
                if mode == "warmShellPermission", case .failed = phase {
                    precondition(snapshot == nil)
                    print("warm shell fixture: denied ticket does not expose cached sessions")
                    return
                }
                if phase.isConnected, let row = snapshot?.presentation.byID["focused"] {
                    let expected = mode == "warmShellReplay" ? "Replayed" : mode == "warmShellUnchanged" ? "Original" : "Fresh"
                    if row.title == expected {
                        print("warm shell fixture:", mode, "delivered", expected)
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            preconditionFailure("Warm/cold reconnect did not deliver the expected authoritative shell")
        }
        if mode == "bulk" {
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            do {
                _ = try await backend.organizeThreads(ids: ["ready"], action: .settle, expectedHost: "other-host")
                preconditionFailure("do not organize an earlier host's selection")
            } catch T3CodeError.disconnected {}
            let result = try await backend.organizeThreads(
                ids: ["ready", "busy", "ready", "held", "removed"], action: .settle, expectedHost: "fixture"
            )
            precondition(result.confirmed == 1 && result.skipped == 3 && result.rejected == 0)
            precondition(result.unconfirmed == 0 && result.unattempted == 0)
            print("bulk triage: explicit eligibility, queued protection, deduplication and pair isolation passed")
            return
        }
        if mode == "shellDeltas" {
            let result = await backend.reconnect()
            precondition(result.isConnected)
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            try await Task.sleep(for: .milliseconds(140))
            let patched = await backend.currentCachedShellSnapshot()?.presentation.byID["focused"]
            precondition(patched?.title == "Patched" && patched?.snoozedUntil == nil)
            precondition(patched?.model == "codex/fixture" && patched?.cwd == "/fixture")
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            let deadline = ContinuousClock.now + .seconds(2)
            var recovered = false
            while ContinuousClock.now < deadline {
                if await backend.currentCachedShellSnapshot()?.presentation.byID["focused"]?.title == "Recovered" {
                    recovered = true
                    break
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            let phase = await backend.currentLinkPhase()
            precondition(recovered && phase.isConnected)
            print("sparse shell sync: explicit null, old-delivery rejection, and focused recovery passed")
            return
        }
        if mode == "hydrateRace" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            while let event = try await iterator.next() {
                if let snapshot = event.timelineSnapshot {
                    precondition(snapshot.timeline.count == 4 && snapshot.timeline.allSatisfy(\.isContentOmitted))
                    break
                }
            }
            async let delayed = backend.fetchTurnItemDetail(threadId: "focused", itemId: "racing")
            while let event = try await iterator.next() {
                if let item = event.timelineItem {
                    precondition(item.id == "racing" && item.toolCall?.output == "fresh live output")
                    break
                }
            }
            // Let the server release the older reply only after the live item
            // was received; no sleep or network timing assumption.
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            let current = try await delayed
            precondition(current?.toolCall?.output == "fresh live output", "late detail must not replace newer stream output")
            let settled = try await backend.fetchTurnItemDetail(threadId: "focused", itemId: "settled")
            precondition(settled?.toolCall?.output == "complete settled output")
            let (detail, _) = try await backend.getSessionDetail(id: "focused", withResources: false)
            precondition(detail.timeline.first?.toolCall?.output == "fresh live output")
            precondition(detail.timeline.dropFirst().first?.toolCall?.output == "complete settled output")
            async let omittedDelayed = backend.fetchTurnItemDetail(threadId: "focused", itemId: "omitted-update")
            while let event = try await iterator.next() {
                if let item = event.timelineItem, item.id == "omitted-update" {
                    precondition(item.toolCall?.isContentOmitted == true)
                    break
                }
            }
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            let hydratedAfterUpdate = try await omittedDelayed
            precondition(hydratedAfterUpdate?.toolCall?.output == "complete after omitted update")
            let (afterHydration, _) = try await backend.getSessionDetail(id: "focused", withResources: false)
            precondition(afterHydration.timeline.first(where: { $0.id == "omitted-update" })?.toolCall?.output
                         == "complete after omitted update")
            async let beforeSnapshot = backend.fetchTurnItemDetail(threadId: "focused", itemId: "new-snapshot")
            while let event = try await iterator.next() {
                if let snapshot = event.timelineSnapshot {
                    precondition(snapshot.timeline.first?.toolCall?.output == "new baseline output")
                    break
                }
            }
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            let discarded = try await beforeSnapshot
            precondition(discarded == nil)
            let (after, _) = try await backend.getSessionDetail(id: "focused", withResources: false)
            precondition(after.timeline.map { $0.toolCall?.output } == ["new baseline output"])
            print("omitted item detail: stale stream and snapshot replies ignored, unchanged row hydrated")
            return
        }
        if mode == "asyncAnswers" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            var full = [CodeTimelineItem]()
            func consumeSnapshot() async throws -> [CodeTimelineItem] {
                while let event = try await iterator.next() {
                    if let snapshot = event.timelineSnapshot { return snapshot.timeline }
                }
                preconditionFailure("expected a native timeline snapshot")
            }
            full = try await consumeSnapshot()
            precondition(full.map(\.id) == ["card-same", "card-later", "bubble-later", "card-unbound", "bubble-late", "bubble-older"])
            for showLateBubble in [false, true, false] {
                _ = try await backend.fetchUsageSummary(payload: .object([:]))
                full = try await consumeSnapshot()
                precondition(full.contains(where: { $0.id == "bubble-later" }))
                precondition(full.contains(where: { $0.id == "card-late" }))
                precondition(full.contains(where: { $0.id == "bubble-late" }) == showLateBubble)
            }
            let older = try await backend.loadOlderHistory(
                sessionId: "focused", oldestVisibleID: "card-same", expectedHost: "fixture"
            )
            precondition(!older.hasMore && older.items.map(\.id) == ["card-older"])
            full = try await consumeSnapshot()
            precondition(full.first?.id == "card-older")
            precondition(!full.contains(where: { $0.id == "bubble-older" }))
            precondition(full.contains(where: { $0.id == "bubble-later" }))
            print("async answers: same/unknown run fold, later run stays visible, live rebinding and history coalesce")
            return
        }
        if mode == "legacyUnicode" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            while let event = try await iterator.next() {
                if let initial = event.timelineSnapshot {
                    precondition(initial.timeline.map(\.id) == ["answer", "thinking"])
                    break
                }
            }
            let steps: [(kind: String, id: String, text: String, ordinal: Int?, file: String?, reference: String?)] = [
                ("text_delta", "answer", "\u{200D}💻", nil, nil, nil),
                ("thinking_delta", "thinking", "\u{301}", nil, nil, nil),
                ("timeline_item", "thinking", "é!", 2, nil, nil),
                ("timeline_item", "answer", "👩‍💻 ready", 1, "fixture.txt", nil),
                ("text_delta", "answer", ".", nil, nil, nil),
                ("timeline_item", "answer", "👩‍💻 ready. Again", 3, "fixture.txt", nil),
                ("timeline_item", "answer", "👩‍💻 ready. Again, see", 3, "fixture.txt", "code-reference"),
                ("text_delta", "answer", " below", nil, nil, nil),
            ]
            for step in steps {
                _ = try await backend.fetchUsageSummary(payload: .object([:]))
                var received = false
                while let event = try await iterator.next() {
                    guard ["text_delta", "thinking_delta", "timeline_item"].contains(event.type) else { continue }
                    precondition(event.type == step.kind,
                                 "legacy \(step.id): expected \(step.kind), received \(event.type)")
                    if step.kind == "timeline_item" {
                        guard let item = event.timelineItem else { preconditionFailure("expected a native Code item") }
                        precondition(item.id == step.id && item.ordinal == step.ordinal)
                        precondition(item.attachments?.first?.name == step.file)
                        precondition(item.contextRecords?.first?.contextId == step.reference)
                        let text = step.id == "thinking" ? item.thinking : item.text
                        precondition(Array(text.utf8) == Array(step.text.utf8))
                    } else {
                        precondition(event.data?.t3String("messageId") == step.id)
                        precondition(event.data?.t3String("delta").map { Array($0.utf8) } == Array(step.text.utf8))
                    }
                    received = true
                    break
                }
                precondition(received)
            }
            print("legacy full text: Unicode-only deltas; rewritten bytes, attachments, references and moved ordinals replaced in full")
            return
        }
        if mode == "approvalRows" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            while let event = try await iterator.next() {
                if event.timelineSnapshot != nil { break }
            }
            for expected in [["拒绝"], ["本会话允许"], []] {
                _ = try await backend.fetchUsageSummary(payload: .object([:]))
                var options: [String]?
                while let event = try await iterator.next() {
                    guard event.type == "approval_request",
                          let request = event.data?.field("request")?.decode(as: CodeApprovalRequest.self)
                    else { continue }
                    precondition(request.id == "pending" && request.sessionId == "focused")
                    options = request.options
                    break
                }
                precondition(options == expected)
            }
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            var resolved = false
            while let event = try await iterator.next() {
                if event.type == "approval_resolved" && event.data?.t3String("requestId") == "pending" {
                    resolved = true
                    break
                }
            }
            precondition(resolved)
            print("runtime item index: late item, same-item replacement, request reassignment and resolution passed")
            return
        }
        if mode == "queue" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            while let event = try await iterator.next() {
                guard let snapshot = event.timelineSnapshot else { continue }
                precondition(snapshot.timeline.isEmpty && snapshot.queuedRuns.map(\.id) == ["a"])
                break
            }
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            while let event = try await iterator.next() {
                precondition(event.timelineItem == nil, "queued input must not appear twice or before delivery")
                guard let queue = event.queuedRuns, queue.map(\.id) == ["a", "b"] else { continue }
                precondition(queue.last?.attachmentCount == 1)
                break
            }

            // The RPC acknowledges before the updated rows come back. The second move
            // must use the confirmed order, not the stale order still rendered by the phone.
            try await backend.changeQueue(sessionId: "focused", expectedHost: "fixture", change: .move(id: "b", up: true))
            try await backend.changeQueue(sessionId: "focused", expectedHost: "fixture", change: .move(id: "b", up: false))
            var sawRestoredOrder = false
            while let event = try await iterator.next() {
                if event.queuedRuns?.map(\.id) == ["b", "a"] { sawRestoredOrder = true }
                if sawRestoredOrder && event.queuedRuns?.map(\.id) == ["a", "b"] { break }
            }
            precondition(sawRestoredOrder)
            try await backend.changeQueue(sessionId: "focused", expectedHost: "fixture", change: .start(id: "b"))
            var restoredInput = false
            while let event = try await iterator.next() {
                if event.timelineItem?.originMessageID == "message-b" { restoredInput = true }
                if restoredInput && event.queuedRuns?.map(\.id) == ["a"] { break }
            }
            precondition(restoredInput)
            print("T3 2.6 queue: new runs, attachment patch, two ordered gestures, selected start, and delivered input passed")
            return
        }
        if mode == "controls" {
            await backend.focusThread("focused")
            let connection = await backend.reconnect()
            precondition(connection.isConnected)
            do {
                _ = try await backend.workingTreeStats(cwd: "/workspace/app", expectedHost: "old-pair")
                preconditionFailure("must not query the new host for an old worktree")
            } catch T3CodeError.disconnected {}
            let stats = try await backend.workingTreeStats(cwd: "/workspace/app", expectedHost: "fixture")
            precondition(stats?.added == 5 && stats?.removed == 2)
            let (detail, _) = try await backend.getSessionDetail(id: "focused", withResources: false)
            let changed = try await backend.updateConfig(sessionId: "focused", thinkingLevel: "low")
            precondition(changed.instanceID == "gateway" && changed.model == "gateway/openai/gpt-fixture")
            precondition(changed.thinkingLevel == "low")
            guard let request = detail.pendingApprovals.first else { preconditionFailure("missing synthetic approval") }
            // Retrying the same explicit action after the receipt never dispatches it twice.
            for _ in 0..<2 {
                try await backend.respondApproval(sessionId: "focused", request: request, feedback: "fixture only",
                                                  confirmed: false, value: nil, cancelled: false)
            }
            let original = CodeScheduledTask(id: "fixture-task", title: "Before", prompt: "Neutral fixture", enabled: true,
                scheduleText: "每天 09:00", definition: .object([
                    "projectId": .string("project"),
                    "schedule": .object(["type": .string("fixed_time"), "timeOfDay": .string("09:00")])]))
            try await backend.saveScheduledTask(original: original, title: "After", prompt: "Neutral fixture",
                projectID: "project", schedule: .object(["type": .string("fixed_time"), "timeOfDay": .string("09:30")]))
            let source = "not included\nneutral line\nnot included"
            let range = (source as NSString).range(of: "neutral")
            guard let quote = CodeFileQuote.select(relativePath: "src/fixture.txt", source: source, range: range) else {
                preconditionFailure("test source range was resolvable")
            }
            try await backend.sendMessage(
                CodePendingSubmission(sessionID: "focused", text: "Explain", mode: "queue", fileQuotes: [quote]),
                expectedHost: "fixture"
            )
            print("模型、拒绝反馈、定时编辑和文件引用的真实传输格式通过")
            return
        }
        if mode == "protocol" {
            await backend.focusThread("focused")
            let connected = await backend.reconnect()
            precondition(connected.isConnected)
            let asset = try await backend.readWorkspaceFile(path: "/workspace/app/fixture.pdf")
            guard case .bytes(let path, let bytes, let mime, _) = asset else {
                preconditionFailure("The direct T3 file route should supply a binary asset")
            }
            precondition(path == "/workspace/app/fixture.pdf" && mime == "application/pdf")
            precondition(bytes == Data("%PDF-1.7 mock file".utf8))
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: -1)
            var iterator = stream.makeAsyncIterator()
            while let event = try await iterator.next(), event.type != "timeline_sync" {}
            async let historyA = backend.loadOlderHistory(
                sessionId: "focused", oldestVisibleID: "answer", expectedHost: "fixture"
            )
            async let historyB = backend.loadOlderHistory(
                sessionId: "focused", oldestVisibleID: "answer", expectedHost: "fixture"
            )
            let history = try await [historyA, historyB]
            precondition(history.allSatisfy { !$0.hasMore && $0.items.first?.id == "older" })
            precondition(history.contains { $0.items.map(\.id) == ["older"] })
            _ = try await backend.fetchUsageSummary(payload: .object([:]))
            var sawDelta = false
            while let event = try await iterator.next() {
                if event.type == "text_delta" {
                    precondition(event.data?.t3String("delta") == " connected")
                    sawDelta = true
                }
                if event.type == "timeline_sync" && sawDelta {
                    let timeline = event.timelineSnapshot?.timeline
                    precondition(timeline?.first?.text == "🧪 connected")
                    break
                }
            }
            precondition(sawDelta)
            let stable = await backend.currentLinkPhase()
            precondition(stable.isConnected)
            print("直连 T3 文件、UTF-16 增量、错误偏移只恢复当前线程通过")
            return
        }
        if mode == "parallel" {
            await backend.focusThread("focused")
            let result = await backend.reconnect()
            precondition(result.isConnected)
            try await Task.sleep(for: .milliseconds(180))
            let snapshot = await backend.currentCachedShellSnapshot()
            precondition(snapshot?.presentation.list.sessions.first?.title == "updated")
            let stream = backend.streamEvents(sessionId: "focused", afterSeq: 42)
            var events = stream.makeAsyncIterator()
            let first = try await events.next()
            precondition(first?.type == "timeline_sync")
            print("列表、配置、当前会话并行订阅及后续增量通过")
            return
        }
        if mode == "healthy" {
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            try await Task.sleep(for: .milliseconds(120))
            await backend.handleNetworkPathChange(signature: "模拟无线", satisfied: true, cellularOnly: false)
            try await Task.sleep(for: .milliseconds(350))
            let snapshot = await backend.currentCachedShellSnapshot()
            precondition(snapshot?.presentation.list.sessions.first?.title == "original")
            print("旧连接健康，撤销切网候选通过")
            return
        }
        if mode == "drops" || mode == "silent" {
            let goal = mode == "drops" ? 101 : 2
            let start = ContinuousClock.now
            let phases = backend.observeLinkPhase()
            let initial = await backend.reconnect()
            precondition(initial.isConnected)
            var count = 0
            for await phase in phases where phase.isConnected {
                count += 1
                if count == goal { break }
            }
            precondition(count == goal)
            if mode == "silent" {
                let elapsed = start.duration(to: .now)
                // The idle window itself is 15 seconds, before the next connect.
                // Exact ping and clock boundaries are exercised without sleeps.
                precondition(elapsed >= .seconds(15) && elapsed < .seconds(24))
            }
            print(mode == "drops" ? "连续断线恢复 100 次" : "静默失联恢复", start.duration(to: .now))
            return
        }
        let first = await backend.reconnect()
        precondition(!first.isConnected)
        for _ in 0..<120 {
            if await backend.currentLinkPhase().isConnected { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        let recovered = await backend.connectionSnapshot()
        precondition(recovered.isConnected)
        let stale = Task { await backend.reconnect() }
        try await Task.sleep(for: .milliseconds(400))
        let pending = await backend.connectionSnapshot()
        precondition(!pending.isConnected)
        let forced = await backend.reconnect()
        precondition(forced.isConnected)
        _ = await stale.value
        try await Task.sleep(for: .seconds(1))
        let stable = await backend.connectionSnapshot()
        precondition(stable.isConnected)
        await backend.handleDidEnterBackground()
        await backend.verifyConnectionOnForeground()
        try await Task.sleep(for: .seconds(1))
        let foreground = await backend.connectionSnapshot()
        precondition(foreground.isConnected)
        let failed = await backend.reconnect()
        precondition(!failed.isConnected)
        let immediate = await backend.reconnect()
        precondition(immediate.isConnected)
        try await Task.sleep(for: .seconds(1))
        let final = await backend.connectionSnapshot()
        precondition(final.isConnected)
        print("连续失败、首份快照、手动抢占、旧任务隔离、前台探活、断线恢复及退避取消通过")
    }
}
struct MacFileEntry: Decodable, Identifiable, Hashable, Sendable {
    let name: String
    let path: String
    let isDir: Bool
    let size: Int

    var id: String { path }
}

struct MacFileListing: Decodable, Sendable {
    let path: String
    let parent: String?
    let entries: [MacFileEntry]
}

import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct MacFileListing: Sendable {}

// Standalone check: the production T3Client actor is exercised with a deterministic wire peer.
enum T3CodeError: Error { case timeout }
enum ClaudeDateParser {
    static func parse(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
}

private final class FixtureSocket: T3WebSocket, @unchecked Sendable {
    private typealias Message = URLSessionWebSocketTask.Message
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Message, Error>?
    private var incoming: [Message] = []
    private var outgoing: [String] = []
    private var closed = false
    private var requestURL: URL?

    func bind(_ url: URL) { lock.withLock { requestURL = url } }
    func url() -> URL? { lock.withLock { requestURL } }
    func resume() {}
    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try lock.withLock {
            guard !closed else { throw URLError(.networkConnectionLost) }
            guard case .string(let value) = message else { return }
            outgoing.append(value)
        }
    }
    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if !incoming.isEmpty {
                    continuation.resume(returning: incoming.removeFirst())
                } else if closed {
                    continuation.resume(throwing: URLError(.networkConnectionLost))
                } else {
                    precondition(waiter == nil)
                    waiter = continuation
                }
            }
        }
    }
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        lock.withLock {
            closed = true
            waiter?.resume(throwing: URLError(.networkConnectionLost))
            waiter = nil
        }
    }
    func push(_ text: String) { pushMessage(.string(text)) }
    func push(_ data: Data) { pushMessage(.data(data)) }
    private func pushMessage(_ value: Message) {
        lock.withLock {
            if let waiter {
                self.waiter = nil
                waiter.resume(returning: value)
            } else {
                incoming.append(value)
            }
        }
    }

    func next(_ match: String, field: String = "tag") async throws -> [String: CodeJSONValue] {
        let end = ContinuousClock.now + .seconds(3)
        while ContinuousClock.now < end {
            let found: [String: CodeJSONValue]? = lock.withLock {
                for (index, raw) in outgoing.enumerated() {
                    if let value = try? JSONDecoder().decode(CodeJSONValue.self, from: Data(raw.utf8)),
                       let fields = value.objectValue, fields[field]?.stringValue == match {
                        outgoing.remove(at: index)
                        return fields
                    }
                }
                return nil
            }
            if let found { return found }
            try await Task.sleep(for: .milliseconds(3))
        }
        throw URLError(.timedOut)
    }
}

@main
struct T3TransportChecks {
    private static func connect(_ socket: FixtureSocket) async throws -> T3Client {
        let client = T3Client(
            credentials: T3Credentials(baseURL: URL(string: "https://fixture.invalid/base")!, accessToken: "test"),
            makeSocket: { url in socket.bind(url); return socket }
        )
        try await client.connect(skipDescriptorCheck: true, preFetchedTicket: "fake-ticket")
        let url = socket.url().flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        precondition(url?.scheme == "wss" && url?.path == "/base/ws")
        precondition(url?.queryItems?.contains(URLQueryItem(name: "frameParts", value: "1")) == true)
        return client
    }

    static func main() async throws {
        try await streamedFrames()
        try await retryAfterLostAck()
        try await cancellationAndOversize()
        textDeltaAndHistory()
        fileScopeBoundaries()
        print("T3 v2 wire, fragmented UTF-8, RPC errors, cancellation, bounds, and durable outbox passed")
    }

    private static func streamedFrames() async throws {
        let socket = FixtureSocket()
        let client = try await connect(socket)
        let events = await client.subscribe("orchestration.subscribeShell")
        let req = try await socket.next("orchestration.subscribeShell")
        let id = req["id"]!.intValue!
        let prefix = #"{"_tag":"Chunk","requestId":"\#(id)","values":[{"kind":"snapshot","text":""#
        socket.push("\u{1e}" + prefix + "正在")
        socket.push("\u{1e}同步🧪")
        socket.push(#""}]}"#)
        var iterator = events.makeAsyncIterator()
        let first = try await iterator.next()
        precondition(first?.objectValue?["text"] == .string("正在同步🧪"))
        let ack = try await socket.next("Ack", field: "_tag")
        precondition(ack["requestId"] == .string(String(id)))
        socket.push(#"{"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Failure","cause":[{"_tag":"Fail","error":{"message":"Permission denied"}}]}}"#)
        do {
            _ = try await iterator.next()
            preconditionFailure("A stream rejection must not look like a clean EOF")
        } catch T3ClientError.serverFailure(let detail) {
            precondition(detail == "Permission denied")
        }

        let unit = Task { try await client.call("fixture.unit") }
        let unitID = try await socket.next("fixture.unit")["id"]!.intValue!
        socket.push(#"{"_tag":"Exit","requestId":\#(unitID),"exit":{"_tag":"Success"}}"#)
        let unitValue = try await unit.value
        precondition(unitValue == .null)

        let failed = Task { try await client.call("fixture.protocol-error") }
        _ = try await socket.next("fixture.protocol-error")
        socket.push(#"{"_tag":"Defect","defect":{"name":"Error","message":"Synthetic peer error"}}"#)
        do {
            _ = try await failed.value
            preconditionFailure("A structured defect must terminate the socket immediately")
        } catch T3ClientError.invalidFrame {}
        await client.disconnect()
    }

    private static func retryAfterLostAck() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = root.appendingPathComponent("test.json")
        let attachment = CodeAttachmentUpload(kind: "file", name: "fixture.txt", mimeType: "text/plain",
                                              dataBase64: "eA==", uploadedAttachmentId: "attachment-1", uploadedSizeBytes: 1)
        var entry = CodePendingSubmission(sessionID: "test-thread", text: "先收信再断线🧪", mode: "prompt",
                                          attachments: [attachment], status: .sending)
        let missingJournal = try T3OutboxJournal.load(at: journal)
        precondition(missingJournal == nil)
        try T3OutboxJournal.save([entry], at: journal)
        let first = FixtureSocket()
        let before = try await connect(first)
        let initial = T3MessageSubmission.payload(for: entry)!
        let request1 = Task { try await before.call("orchestration.dispatchCommand", payload: initial) }
        let seen = try await first.next("orchestration.dispatchCommand")["payload"]!.objectValue!
        var receipts: Set<CodeJSONValue> = [seen["commandId"]!]
        first.cancel(with: .goingAway, reason: nil)
        do {
            _ = try await request1.value
            preconditionFailure("A lost send acknowledgement must be a transport failure")
        } catch let error as URLError { precondition(error.code == .networkConnectionLost) }

        // Restart from disk, making no assumptions about which route delivered the first request.
        entry = try T3OutboxJournal.load(at: journal)![0]
        entry.restoreForDelivery()
        precondition(entry.status == .waitingForConnection)
        let retry = T3MessageSubmission.payload(for: entry)!
        precondition(initial == retry)
        let second = FixtureSocket()
        let after = try await connect(second)
        let request2 = Task { try await after.call("orchestration.dispatchCommand", payload: retry) }
        let received = try await second.next("orchestration.dispatchCommand")
        let replay = received["payload"]!.objectValue!
        precondition(!receipts.insert(replay["commandId"]!).inserted && receipts.count == 1)
        precondition(replay["messageId"] == seen["messageId"] && replay["attachments"] == seen["attachments"])
        precondition(replay["deliveryIntent"] == .string("auto"))
        let id = received["id"]!.intValue!
        second.push(#"{"_tag":"Exit","requestId":\#(id),"exit":{"_tag":"Success","value":{"sequence":1}}}"#)
        let ok = try await request2.value
        precondition(ok.objectValue?["sequence"] == .int(1))

        var legacy = entry
        legacy.deliveryProtocol = nil
        try T3OutboxJournal.save([legacy], at: journal)
        var restored = try T3OutboxJournal.load(at: journal)![0]
        restored.restoreForDelivery()
        guard case .failed = restored.status else { preconditionFailure("Legacy pending queues must not auto-send") }
        precondition(T3MessageSubmission.payload(for: restored) == nil)

        var queued = entry
        queued.mode = "queue"
        let payload = T3MessageSubmission.payload(for: queued)?.objectValue
        precondition(payload?["dispatchMode"]?.objectValue?["type"] == .string("queue_after_active"))
        precondition(payload?["deliveryIntent"] == nil)
        await after.disconnect()
    }

    private static func textDeltaAndHistory() {
        let stamp = "2026-12-15T00:00:00.000Z"
        var messages: [String: CodeJSONValue] = [
            "message": .object(["id": .string("message"), "text": .string("🧪"),
                                 "streaming": .bool(true)]),
        ]
        var items: [String: CodeJSONValue] = [
            "item": .object(["id": .string("item"), "messageId": .string("message"),
                              "type": .string("assistant_message"), "text": .string("🧪"),
                              "status": .string("running"), "streaming": .bool(true)]),
        ]
        var plans: [String: CodeJSONValue] = [
            "plan": .object(["id": .string("plan"), "kind": .string("proposed_plan"),
                              "status": .string("draft"), "markdown": .string("draft")]),
        ]
        let partial: [String: CodeJSONValue] = [
            "target": .string("message"), "id": .string("message"), "mirrorItemId": .string("item"),
            "offset": .int(2), "chunk": .string("完成"), "occurredAt": .string(stamp),
            "done": .bool(true),
        ]
        var broken = partial
        broken["offset"] = .int(1)
        precondition(T3ThreadDelta.apply(.object(broken), messages: &messages, items: &items, plans: &plans) == nil)
        precondition(messages["message"]?.t3String("text") == "🧪" && items["item"]?.t3String("text") == "🧪")
        broken = partial
        broken["mirrorItemId"] = .string("wrong")
        precondition(T3ThreadDelta.apply(.object(broken), messages: &messages, items: &items, plans: &plans) == nil)
        let result = T3ThreadDelta.apply(.object(partial), messages: &messages, items: &items, plans: &plans)
        precondition(result?.item?.t3String("text") == "🧪完成" && result?.done == true)
        precondition(items["item"]?.t3String("status") == "completed" && items["item"]?.t3String("completedAt") == stamp)
        precondition(messages["message"]?.t3Bool("streaming") == false)
        precondition(T3ThreadDelta.apply(.object(partial), messages: &messages, items: &items, plans: &plans) == nil)
        let planStep = T3ThreadDelta.apply(.object([
            "target": .string("plan"), "id": .string("plan"), "offset": .int(5),
            "chunk": .string(" change"), "occurredAt": .string(stamp),
        ]), messages: &messages, items: &items, plans: &plans)
        precondition(planStep != nil && plans["plan"]?.t3String("markdown") == "draft change")

        func row(_ id: String, _ ordinal: Int, _ text: String) -> CodeTimelineItem {
            var item = CodeTimelineItem(id: id, role: "assistant", text: text, thinking: "", model: nil,
                durationMs: nil, tokensBefore: nil, sourceClient: "fixture", timestamp: stamp, toolCall: nil)
            item.ordinal = ordinal
            return item
        }
        let live = [row("shared", 10, "new"), row("live", 12, "streaming")]
        let older = [row("older", 1, "earlier"), row("shared", 10, "stale")]
        let merged = T3HistoryMerge.prepend(older, to: live)
        precondition(merged.map(\.text) == ["earlier", "new", "streaming"])
        let interleaved = T3HistoryMerge.prepend([row("gap", 11, "restored")], to: live)
        precondition(interleaved.map(\.id) == ["shared", "gap", "live"])

        let base = String(repeating: "模型输出 🧪 ", count: 4_000)
        let chunk = "新增片段" + String(repeating: "x", count: 120)
        var full = base
        var fullBytes = 0
        var deltaBytes = 0
        let encoder = JSONEncoder()
        for i in 1...300 {
            full += chunk
            fullBytes += try! encoder.encode(CodeJSONValue.object([
                "kind": .string("event"), "sequence": .int(i), "event": .object([
                    "type": .string("turn-item.updated"), "payload": .object(["id": .string("item"), "text": .string(full)])
                ])
            ])).count
            deltaBytes += try! encoder.encode(CodeJSONValue.object([
                "kind": .string("text-delta"), "sequence": .int(i), "target": .string("turn-item"),
                "id": .string("item"), "offset": .int(full.utf16.count - chunk.utf16.count),
                "chunk": .string(chunk), "occurredAt": .string(stamp)
            ])).count
        }
        precondition(deltaBytes < fullBytes / 20)
        print("Synthetic 300-frame transcript: \(fullBytes) full JSON bytes, \(deltaBytes) delta JSON bytes (pre-compression)")
    }

    private static func fileScopeBoundaries() {
        let roots = ["/workspace/other", "/workspace/app", "/workspace/app/work trees"]
        let path = T3WorkspacePath.resolve("/workspace/app/work trees/./src/蓝图.md", roots: roots)
        precondition(path?.root == "/workspace/app/work trees" && path?.relativePath == "src/蓝图.md")
        precondition(path?.absolutePath == "/workspace/app/work trees/src/蓝图.md")
        precondition(T3WorkspacePath.resolve("/workspace/app-2/sibling.md", roots: roots) == nil)
        precondition(T3WorkspacePath.resolve("/workspace/app/../draft.md", roots: roots) == nil)
        precondition(T3WorkspacePath.resolve("/elsewhere/fixture.md", roots: ["/"]) == nil)
        precondition(T3WorkspacePath.resolve("/workspace/app", roots: roots)?.relativePath == "")
        precondition(CodeJSONValue.object(["integer": .double(1e40)]).t3Int("integer") == nil)
    }

    private static func cancellationAndOversize() async throws {
        let socket = FixtureSocket()
        let client = try await connect(socket)
        let stream = await client.subscription("fixture.cancel-stream", payload: .object([:]))
        _ = try await socket.next("fixture.cancel-stream")
        await client.cancelSubscription(stream)
        let cancelled = try await socket.next("Interrupt", field: "_tag")
        precondition(cancelled["requestId"] == .int(stream.id))
        var iterator = stream.stream.makeAsyncIterator()
        do {
            _ = try await iterator.next()
            preconditionFailure("A cancelled stream must wake its waiter")
        } catch is CancellationError {}

        let pending = Task { try await client.call("fixture.oversize") }
        _ = try await socket.next("fixture.oversize")
        let fragment = Data([0x1e]) + Data(repeating: UInt8(ascii: "x"), count: 1024 * 1024)
        for _ in 0..<33 { socket.push(fragment) }
        do {
            _ = try await pending.value
            preconditionFailure("A peer must not grow the fragment buffer without limit")
        } catch T3ClientError.invalidFrame {}
        await client.disconnect()
    }
}

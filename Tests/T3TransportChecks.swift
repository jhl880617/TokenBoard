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
        heartbeatPolicy()
        try await streamedFrames()
        try await retryAfterLostAck()
        try await cancellationAndOversize()
        textDeltaAndHistory()
        workingTreeRefresh()
        orderedHistoryPages()
        queueMovesAndVisibility()
        try sparseShell()
        try warmShellReplay()
        try fileQuoteContext()
        bulkTriagePolicy()
        fileScopeBoundaries()
        try modelWirePolicy()
        runtimeItemIndexPolicy()
        asyncAnswerIndexPolicy()
        try approvalReplyPolicy()
        try scheduledEditPolicy()
        print("T3 v2 wire, fragmented UTF-8, RPC errors, cancellation, bounds, and durable outbox passed")
    }

    private static func heartbeatPolicy() {
        let birth = ContinuousClock.now
        func at(_ second: Int) -> ContinuousClock.Instant { birth + .seconds(second) }

        var policy = T3HeartbeatState()
        precondition(policy.decide(now: at(4), lastActivity: birth) == .sleep(until: at(5)))
        precondition(policy.decide(now: at(5), lastActivity: birth) == .ping)
        precondition(policy.decide(now: at(10), lastActivity: birth) == .ping)
        precondition(policy.decide(now: at(14), lastActivity: birth) == .sleep(until: at(15)))
        precondition(policy.decide(now: at(15), lastActivity: birth) == .close)

        policy = T3HeartbeatState()
        precondition(policy.decide(now: at(5), lastActivity: birth) == .ping)
        precondition(policy.decide(now: at(9), lastActivity: at(8)) == .sleep(until: at(13)))
        precondition(policy.decide(now: at(13), lastActivity: at(8)) == .ping)
        precondition(policy.decide(now: at(15), lastActivity: at(8)) == .sleep(until: at(18)))
        precondition(policy.decide(now: at(23), lastActivity: at(8)) == .close)

        policy = T3HeartbeatState()
        precondition(policy.decide(now: at(30), lastActivity: birth) == .ping)
        precondition(policy.decide(now: at(34), lastActivity: birth) == .sleep(until: at(35)))
        precondition(policy.decide(now: at(35), lastActivity: birth) == .close,
                     "slow scheduling must still give the first ping its minimum grace")
    }

    private static func runtimeItemIndexPolicy() {
        func item(_ id: String, _ request: String?, _ title: String = "") -> CodeJSONValue {
            .object(["id": .string(id), "requestId": request.map(CodeJSONValue.string) ?? .null,
                     "title": .string(title)])
        }
        func reference(_ request: String, _ items: [String: CodeJSONValue]) -> CodeJSONValue? {
            items.values.reduce(nil) { previous, candidate in
                candidate.t3String("requestId") == request ? candidate : previous
            }
        }
        var index = T3RuntimeItemIndex()
        var items: [String: CodeJSONValue] = [:]
        func update(_ id: String, _ current: CodeJSONValue?) {
            let previous = items[id]
            items[id] = current
            index.replace(id: id, previous: previous, current: current)
        }
        func lookup(_ id: String) -> CodeJSONValue? { index.items(for: [id], in: items)[id] }
        update("noise", item("noise", nil))
        update("one", item("one", "r1", "Old"))
        precondition(lookup("r1") == items["one"])
        update("one", item("one", "r1", "Fresh"))
        precondition(lookup("r1")?.t3String("title") == "Fresh")
        update("one", item("one", "r2"))
        precondition(lookup("r1") == nil)
        update("two", item("two", "r2"))
        precondition(lookup("r2") == reference("r2", items),
                     "duplicates use the same canonical selection as an uncached read")
        update("first-other", item("first-other", "r3"))
        update("second-other", item("second-other", "r3"))
        update("single", item("single", "unique"))
        let contested = index.items(for: ["r2", "r3", "unique", "missing"], in: items)
        precondition(contested == ["r2": reference("r2", items)!, "r3": reference("r3", items)!,
                                   "unique": items["single"]!])
        update("two", item("two", nil))
        precondition(lookup("r2") == items["one"])
        update("one", nil)
        precondition(lookup("r2") == nil)

        // History can add a relation without touching a more recent item.
        update("older", item("older", "history-request"))
        precondition(lookup("history-request") == items["older"])
        for n in 0..<4_100 { update("item-\(n)", item("item-\(n)", "request-\(n)")) }
        precondition(lookup("request-4099") == items["item-4099"])
        precondition(lookup("history-request") == items["older"])
        update("extra", item("extra", "request-4099", "duplicate after the cap"))
        let pending = Set((4_060..<4_100).map { "request-\($0)" } + ["history-request", "missing"])
        let expected = Dictionary(uniqueKeysWithValues: pending.compactMap { id in
            reference(id, items).map { (id, $0) }
        })
        precondition(index.items(for: pending, in: items) == expected && expected.count == 41)
        precondition(index.items(for: [], in: items).isEmpty)
        update("older", nil)
        precondition(lookup("history-request") == nil)

        index.reset()
        items.removeAll()
        update("later", item("later", "r2"))
        precondition(lookup("request-4099") == nil)
        precondition(lookup("r2") == items["later"])
    }

    private static func asyncAnswerIndexPolicy() {
        func question(_ id: String, _ request: String, _ run: String?, offset: Int,
                      value: CodeJSONValue = .string("selected")) -> CodeJSONValue {
            .object([
                "id": .string(id), "type": .string("user_input_request"),
                "ordinal": .int(offset), "runId": run.map(CodeJSONValue.string) ?? .null,
                "questionAnswer": .object(["requestId": .string(request), "answers": .object(["one": value])]),
            ])
        }

        var index = T3AsyncAnswerIndex()
        var items: [String: CodeJSONValue] = [:]
        var ordered: [String] = []
        func update(_ current: CodeJSONValue) {
            let id = current.t3String("id")!, old = items[id]
            T3TurnItemOrder.upsert(current, items: &items, order: &ordered)
            index.replace(itemID: id, previous: old, current: current)
        }
        func bindings(_ keys: Set<String>) -> [String: T3AsyncAnswerIndex.Run] {
            index.bindings(for: keys, items: items, order: ordered)
        }
        precondition(!index.hasAssociations)
        update(question("first", "same", "r1", offset: 1))
        update(question("nil", "no-run", nil, offset: 2))
        update(question("blank", "blank", "r1", offset: 3, value: .string("")))
        update(question("null", "not-answered", nil, offset: 4, value: .null))
        precondition(bindings(["async-answer:same", "async-answer:no-run", "async-answer:blank", "async-answer:not-answered"])
                     == ["async-answer:same": .init(id: "r1"), "async-answer:no-run": .init(id: nil),
                         "async-answer:blank": .init(id: "r1")])
        update(question("second", "same", "r2", offset: 8))
        update(question("old", "same", "older", offset: 5))
        precondition(bindings(["async-answer:same"])["async-answer:same"]?.id == "r2")
        update(question("second", "changed", "r2", offset: 8))
        precondition(bindings(["async-answer:same", "async-answer:changed"]) ==
                     ["async-answer:same": .init(id: "older"), "async-answer:changed": .init(id: "r2")])
        update(question("old", "same", "older", offset: 0))
        precondition(bindings(["async-answer:same"])["async-answer:same"]?.id == "r1")

        for n in 0..<4_100 { update(question("question-\(n)", "req-\(n)", "run-\(n)", offset: n + 10)) }
        let keys = Set((4_060..<4_100).map { "async-answer:req-\($0)" } + ["async-answer:no-run", "async-answer:missing"])
        var reference: [String: T3AsyncAnswerIndex.Run] = [:]
        for id in ordered {
            if let row = items[id], let key = T3AsyncAnswerIndex.questionAnswerMessageID(row), keys.contains(key) {
                reference[key] = .init(id: row.t3String("runId"))
            }
        }
        precondition(bindings(keys) == reference && reference.count == 41)
        index = T3AsyncAnswerIndex()
        ordered.removeAll()
        items.removeAll()
        precondition(bindings(keys).isEmpty && !index.hasAssociations)
        print("async answer lookup: authoritative order, unanswered content, move, ambiguity, cap and reset passed")
    }

    private static func warmShellReplay() throws {
        func encoded(_ s: String) throws -> CodeJSONValue {
            try JSONDecoder().decode(CodeJSONValue.self, from: Data(s.utf8))
        }
        let original = try encoded(#"{"id":"focused","title":"Original","snoozedUntil":"tomorrow"}"#)
        let route = URL(string: "https://fixture.local:4312/a")!
        let credential = Data([4, 7])
        let origin = T3ShellResumeOrigin(host: "host-1", route: route, credential: credential)
        precondition(origin == T3ShellResumeOrigin(host: "host-1", route: route, credential: credential))
        precondition(origin != T3ShellResumeOrigin(host: "host-2", route: route, credential: credential))
        precondition(origin != T3ShellResumeOrigin(host: "host-1", route: route, credential: Data([8])))
        precondition(origin != T3ShellResumeOrigin(host: "host-1",
                       route: URL(string: "https://fixture.local:4312/b")!, credential: credential))
        precondition(T3ShellReplay(rows: [:], archived: [:], projects: [:], sequence: 10) == nil)
        func start() -> T3ShellReplay {
            T3ShellReplay(rows: ["focused": original], archived: [:], projects: [:], sequence: 10)!
        }

        let exact = try encoded(#"{"kind":"synchronized"}"#)
        let finish = try encoded(#"{"kind":"synchronized","throughSequence":19}"#)
        let patch = try encoded(#"{"kind":"thread.patched","sequence":12,"location":"active","threadId":"focused","patch":{"title":"Replayed","snoozedUntil":null}}"#)
        let orderedCursor = try encoded(#"{"kind":"cursor","sequence":15}"#)
        let regressedCursor = try encoded(#"{"kind":"cursor","sequence":11}"#)
        let conflictingDuplicate = try encoded(#"{"kind":"cursor","sequence":12}"#)
        let missingBase = try encoded(#"{"kind":"thread.patched","sequence":13,"location":"active","threadId":"other","patch":{"title":"Missing"}}"#)
        let snapshotRequired = try encoded(#"{"kind":"snapshot-required"}"#)
        let malformedMarker = try encoded(#"{"kind":"synchronized","throughSequence":null}"#)
        let fresh = try encoded(#"{"kind":"snapshot","snapshot":{"threads":[],"projects":[],"snapshotSequence":1}}"#)
        let enrichment = try encoded(#"{"kind":"snapshot","resolvedRepositoryIdentityRoots":["/fixture"],"snapshot":{"threads":[],"projects":[],"snapshotSequence":16}}"#)

        var replay = start()
        precondition(replay.request.t3Int("afterSequence") == 10)
        precondition(replay.consume(enrichment) == .waiting)
        guard case .resumed(let untouched) = replay.consume(exact) else { preconditionFailure("same cursor") }
        precondition(untouched.field("snapshot")?.t3Int("snapshotSequence") == 10)
        precondition(untouched.field("snapshot")?.t3Array("threads") == [original])

        replay = start()
        precondition(replay.consume(patch) == .waiting)
        precondition(replay.consume(patch) == .waiting)
        precondition(replay.consume(orderedCursor) == .waiting)
        guard case .resumed(let updated) = replay.consume(finish) else { preconditionFailure("numbered marker") }
        let data = updated.field("snapshot")
        precondition(data?.t3Int("snapshotSequence") == 19)
        precondition(data?.t3Array("threads").first?.t3String("title") == "Replayed")
        precondition(data?.t3Array("threads").first?.objectValue?["snoozedUntil"] == .null)

        replay = start()
        precondition(replay.consume(patch) == .waiting && replay.consume(exact) == .fullRequired)
        replay = start()
        precondition(replay.consume(patch) == .waiting && replay.consume(regressedCursor) == .fullRequired)
        replay = start()
        precondition(replay.consume(patch) == .waiting && replay.consume(conflictingDuplicate) == .fullRequired)
        replay = start()
        precondition(replay.consume(missingBase) == .fullRequired)
        replay = start()
        precondition(replay.consume(snapshotRequired) == .fullRequired)
        replay = start()
        precondition(replay.consume(malformedMarker) == .fullRequired)
        replay = start()
        precondition(replay.consume(fresh) == .fresh(fresh))
        replay = start()
        for _ in 0..<192 { precondition(replay.consume(enrichment) == .waiting) }
        precondition(replay.consume(enrichment) == .fullRequired)

        var rows: [String: CodeJSONValue] = [:]
        for i in 0..<4_000 {
            let id = "thread-\(i)"
            rows[id] = .object(["id": .string(id), "title": .string("Representative Code shell run"),
                                "projectId": .string("repo"), "status": .string("idle"),
                                "updatedAt": .string("2026-12-15T08:00:00.000Z")])
        }
        var large = T3ShellReplay(rows: rows, archived: [:], projects: [:], sequence: 10)!
        let requestBytes = try JSONEncoder().encode(large.request).count
        guard case .resumed(let full) = large.consume(exact) else { preconditionFailure("large same cursor") }
        let returned = Dictionary(uniqueKeysWithValues: full.field("snapshot")!.t3Array("threads").map {
            ($0.t3String("id")!, $0)
        })
        precondition(returned == rows)
        let coldBytes = try JSONEncoder().encode(full).count
        let warmBytes = try JSONEncoder().encode(exact).count + requestBytes
        precondition(coldBytes > warmBytes * 100)
        print("warm same-cursor synthetic 4,000-row shell, identical cached rows: full shell \(coldBytes) bytes, warm request + completion \(warmBytes) bytes before framing")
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
        // 草稿不参与重发，容器换路径后视频仍从应用持久目录读取。
        let video = CodeAttachmentUpload(kind: "file", name: "clip.mov", mimeType: "video/quicktime",
            dataBase64: "", previewData: Data([1, 2]), localFileURL: root.appendingPathComponent("TokenBoardDraftMedia/clip.mov"),
            uploadState: .uploading)
        try T3OutboxJournal.save([entry], drafts: ["other": [video], "third": [attachment]], at: journal)
        let snapshot = try T3OutboxJournal.loadSnapshot(at: journal)!
        precondition(snapshot.entries.count == 1 && snapshot.entries.first?.id == entry.id)
        let restoredVideo = snapshot.drafts["other"]!.first!
        precondition(restoredVideo.id == video.id && restoredVideo.uploadState == .idle)
        precondition(restoredVideo.localFileURL == CodeAttachmentUpload.mediaDirectory.appendingPathComponent("clip.mov"))
        precondition(restoredVideo.previewData == video.previewData && snapshot.drafts["third"]?.first?.uploadState == .uploaded)
        precondition(snapshot.drafts["test-thread"] == nil)
        try T3OutboxJournal.save([entry], at: journal)
        let legacySnapshot = try T3OutboxJournal.loadSnapshot(at: journal)!
        precondition(legacySnapshot.drafts.isEmpty && legacySnapshot.entries.first?.id == entry.id)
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
        for (base, suffix) in [
            ("normal line", "\n- more"),
            ("用量🧪", "第二行"),
            ("e", "\u{301}"),
            ("👩", "\u{200D}💻"),
            ("🌡", "\u{FE0F}"),
        ] {
            let updated = base + suffix
            let delta = T3ThreadDelta.appendedSuffix(from: base, to: updated)
            precondition(delta.map { Array($0.utf8) } == Array(suffix.utf8))
            precondition(Array((base + (delta ?? "")).utf8) == Array(updated.utf8))
        }
        precondition(T3ThreadDelta.appendedSuffix(from: "", to: "initial") == nil)
        precondition(T3ThreadDelta.appendedSuffix(from: "a", to: "a") == nil)
        precondition(T3ThreadDelta.appendedSuffix(from: "abcdef", to: "abc") == nil)
        precondition(T3ThreadDelta.appendedSuffix(from: "before", to: "different after") == nil)
        precondition(T3ThreadDelta.appendedSuffix(from: "Cafe\u{301}", to: "Café!") == nil)
        precondition(T3ThreadDelta.appendedSuffix(from: "Café", to: "Cafe\u{301}!") == nil)

        let stamp = "2026-12-15T00:00:00.000Z"
        let baseItem: [String: CodeJSONValue] = ["id": .string("legacy"), "type": .string("assistant_message"),
                                                "ordinal": .int(1), "text": .string("partial"), "streaming": .bool(true)]
        var suffixItem = baseItem
        suffixItem["text"] = .string("partial answer")
        suffixItem["updatedAt"] = .string(stamp)
        precondition(T3ThreadDelta.legacyItemSuffix(from: .object(baseItem), to: .object(suffixItem)) == " answer")
        for (field, value) in [
            ("ordinal", CodeJSONValue.int(2)),
            ("runId", .string("current-run")),
            ("startedAt", .string(stamp)),
            ("completedAt", .string(stamp)),
            ("streaming", .bool(false)),
            ("attachments", .array([.object(["name": .string("fixture.txt")])])),
            ("context", .object(["records": .array([.object(["contextId": .string("q")])])])),
        ] {
            var replacement = suffixItem
            replacement[field] = value
            precondition(T3ThreadDelta.legacyItemSuffix(from: .object(baseItem), to: .object(replacement)) == nil)
        }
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
        let cached = [row("old-1", 1, "older"), row("old-2", 2, "older"), row("shared", 10, "new"), row("live", 12, "streaming")]
        let synced = [row("shared", 10, "newer"), row("live", 12, "streaming")]
        let preserved = T3HistoryMerge.preservingCachedPrefix(in: cached, snapshot: synced, hasMore: true)
        precondition(preserved.map(\.id) == ["old-1", "old-2", "shared", "live"] && preserved[2].text == "newer")
        precondition(T3HistoryMerge.preservingCachedPrefix(in: cached, snapshot: synced, hasMore: false).map(\.id)
                     == ["shared", "live"])
        precondition(T3HistoryMerge.preservingCachedPrefix(in: [row("other", 0, "x")], snapshot: synced, hasMore: true)
                     .map(\.id) == ["shared", "live"])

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

    private static func json(_ text: String) throws -> CodeJSONValue {
        try JSONDecoder().decode(CodeJSONValue.self, from: Data(text.utf8))
    }

    private static func modelWirePolicy() throws {
        let old = try json(#"{"instanceId":"gateway","model":"openai/gpt-test","options":{"speed":"fast","effort":"max","thinking":"xhigh","trace":true}}"#)
        let options = T3ModelWire.options(in: old)
        precondition(options.count == 4)
        let unchangedSlug = T3ModelWire.resolve(engine: "gateway", model: old.t3String("model"),
                                               availableInstances: ["gateway", "openai"], modelIsSlug: true)
        precondition(unchangedSlug.instanceID == "gateway" && unchangedSlug.slug == "openai/gpt-test")
        let explicit = T3ModelWire.resolve(engine: "gateway", model: "openai/gpt-test", availableInstances: ["openai"])
        precondition(explicit.instanceID == "openai" && explicit.slug == "gpt-test")
        let descriptor = try json(#"{"id":"thinking","type":"select","options":[{"id":"low"},{"id":"xhigh"}]}"#)
        precondition(T3ModelWire.replaceReasoning(requested: nil, descriptor: descriptor, options: options) == options)
        let changed = T3ModelWire.replaceReasoning(requested: "low", descriptor: descriptor, options: options)!
        precondition(changed.contains { $0.t3String("id") == "thinking" && $0.t3String("value") == "low" })
        precondition(changed.contains { $0.t3String("id") == "effort" && $0.t3String("value") == "max" })
        let keepAlias = T3ModelWire.replaceReasoning(requested: "max", descriptor: descriptor, options: options)!
        precondition(keepAlias.contains { $0.t3String("value") == "xhigh" })
        let clear = T3ModelWire.replaceReasoning(requested: "", descriptor: descriptor, options: options)!
        precondition(clear.count == 3 && !clear.contains { $0.t3String("id") == "thinking" })
        precondition(T3ModelWire.replaceReasoning(requested: "unsupported", descriptor: descriptor, options: options) == nil)
        let bool = try json(#"{"id":"thinking","type":"boolean"}"#)
        precondition(T3ModelWire.replaceReasoning(requested: "medium", descriptor: bool, options: []) == nil)
        precondition(T3ModelWire.replaceReasoning(requested: "off", descriptor: bool, options: [])?.first?.t3Bool("value") == false)

        // Codex 9 档推理强度精确匹配（ultra/persistent/minimal/xhigh/max 互不冲突）及非思考选项替换
        let codexReasoning = try json(#"{"id":"reasoningEffort","type":"select","options":[{"id":"none"},{"id":"minimal"},{"id":"low"},{"id":"medium"},{"id":"high"},{"id":"xhigh"},{"id":"max"},{"id":"ultra"},{"id":"persistent"}]}"#)
        let ultra = T3ModelWire.replaceReasoning(requested: "ultra", descriptor: codexReasoning, options: [])!
        precondition(ultra.first?.t3String("value") == "ultra")
        let persistent = T3ModelWire.replaceReasoning(requested: "persistent", descriptor: codexReasoning, options: ultra)!
        precondition(persistent.first?.t3String("value") == "persistent")
        let minimal = T3ModelWire.replaceReasoning(requested: "minimal", descriptor: codexReasoning, options: persistent)!
        precondition(minimal.first?.t3String("value") == "minimal")
        let xhigh = T3ModelWire.replaceReasoning(requested: "xhigh", descriptor: codexReasoning, options: minimal)!
        precondition(xhigh.first?.t3String("value") == "xhigh")
        let serviceTierDesc = try json(#"{"id":"serviceTier","type":"select","options":[{"id":"default"},{"id":"fast"},{"id":"ultrafast"}]}"#)
        let withTier = T3ModelWire.replaceOption(id: "serviceTier", value: .string("ultrafast"), descriptor: serviceTierDesc, options: ultra)!
        precondition(withTier.contains { $0.t3String("id") == "reasoningEffort" && $0.t3String("value") == "ultra" })
        precondition(withTier.contains { $0.t3String("id") == "serviceTier" && $0.t3String("value") == "ultrafast" })
        let ultracodeDesc = try json(#"{"id":"ultracode","type":"boolean"}"#)
        let withBool = T3ModelWire.replaceOption(id: "ultracode", value: .bool(true), descriptor: ultracodeDesc, options: withTier)!
        precondition(withBool.contains { $0.t3String("id") == "ultracode" && $0.t3Bool("value") == true })
    }

    private static func approvalReplyPolicy() throws {
        let key = T3RuntimeReplyBook.Key(threadID: "fixture-thread", requestID: "fake-approval")
        var replies = T3RuntimeReplyBook()
        let original = try json(#"{"type":"runtime-request.respond","decision":"decline"}"#)
        let changed = try json(#"{"type":"runtime-request.respond","decision":"accept"}"#)
        guard case .send(let id) = replies.begin(key, payload: original) else { preconditionFailure() }
        guard case .inFlight = replies.begin(key, payload: original) else { preconditionFailure("duplicate in flight") }
        replies.failed(key, commandID: id, ambiguous: true)
        guard case .conflictingUnconfirmedReply = replies.begin(key, payload: changed) else {
            preconditionFailure("a changed decision cannot retry an ambiguous approval")
        }
        guard case .send(let retryID) = replies.begin(key, payload: original) else { preconditionFailure() }
        precondition(retryID == id)
        replies.accepted(key, commandID: retryID)
        guard case .alreadyAccepted = replies.begin(key, payload: original) else { preconditionFailure() }

        let one = CodeQuestionOption(label: "一", detail: "", value: "a")
        let two = CodeQuestionOption(label: "二", detail: "", value: "b")
        let question = CodeQuestion(id: "q", header: "fixture", prompt: "fixture", options: [one, two],
                                    multiSelect: true, minSelections: 2, allowCustomAnswer: false,
                                    required: true, initialAnswer: "")
        let questions = [question]
        precondition(T3RuntimeReplyBook.encodedAnswers(["q": ["a", "b"]], questions: questions)?.t3Array("q") == [.string("a"), .string("b")])
        precondition(T3RuntimeReplyBook.encodedAnswers(["q": ["a"]], questions: questions) == nil)
        precondition(T3RuntimeReplyBook.encodedAnswers(["q": ["a", "a"]], questions: questions) == nil)
        precondition(T3RuntimeReplyBook.encodedAnswers(["q": ["a", "other"]], questions: questions) == nil)
        precondition(T3RuntimeReplyBook.encodedAnswers(["new-q": ["a","b"]], questions: questions) == nil)
    }

    private static func scheduledEditPolicy() throws {
        let original = CodeScheduledTask(id: "task", title: "First", prompt: "Fixture", enabled: true,
            scheduleText: "09:00", definition: try json(#"{"projectId":"proj","schedule":{"type":"fixed_time","timeOfDay":"09:00","weekdays":[1,5]}}"#))
        let current = try json(#"""
        {"id":"task","title":"First","prompt":"Fixture","enabled":false,"creationSource":"web",
         "projectId":"proj","schedule":{"type":"fixed_time","timeOfDay":"9:00","weekdays":[5,1,5]},
         "workspaceStrategy":{"type":"root"},"modelSelection":{"instanceId":"second","model":"known"},
         "runtimeMode":"approval-required","interactionMode":"default",
         "threadId":"new-binding","threadMode":"continue","sendMode":"steer","gateScript":"fixture"}
        """#)
        let schedule = try json(#"{"type":"fixed_time","timeOfDay":"10:30","weekdays":[2]}"#)
        let patch = T3ScheduledTaskEdit.editPayload(original: original, latest: current, title: "Rename", prompt: "Fixture",
                                                    projectID: "proj", requested: schedule, commandID: "edit-fixture")!
        precondition(patch.t3Bool("requireExisting") == true && patch.t3Bool("enabled") == false)
        precondition(patch.t3String("creationSource") == "web" && patch.field("modelSelection")?.t3String("instanceId") == "second")
        precondition(["threadId","threadMode","sendMode","gateScript","unbindThread"].allSatisfy({ patch.field($0) == nil }))
        precondition(patch.field("schedule")?.t3String("timeOfDay") == "10:30")
        let conflict = try json(#"{"id":"task","title":"Desktop edit","prompt":"Fixture","projectId":"proj","schedule":{"type":"fixed_time","timeOfDay":"09:00","weekdays":[1,5]}}"#)
        precondition(T3ScheduledTaskEdit.editPayload(original: original, latest: conflict, title: "Rename",
            prompt: "Fixture", projectID: "proj", requested: schedule, commandID: "edit-conflict") == nil)
        let once = try json(#"{"type":"once","runAt":"2026-12-16T08:00:00+08:00"}"#)
        precondition(T3ScheduledTaskEdit.schedule(once) == once)
        let webhook = try json(#"{"type":"webhook"}"#)
        precondition(T3ScheduledTaskEdit.schedule(webhook) == nil)
    }

    private static func workingTreeRefresh() {
        var plan = T3WorkingTreeRefreshPlan()
        let now = ContinuousClock.now
        let paths = (0..<16).map { "/fixture/tree-\($0)" }
        plan.offer(paths + paths, now: now)
        var active = plan.takeAvailable()
        precondition(active == Array(paths.prefix(4)))
        // Burst reflects shell notifications arriving while the server is still computing.
        for _ in 0..<32 {
            plan.offer(paths, now: now)
            precondition(plan.takeAvailable().isEmpty)
        }
        var started = active
        while let path = active.first {
            active.removeFirst()
            plan.finish(path, successful: true, now: now)
            let next = plan.takeAvailable()
            started += next
            active += next
            precondition(active.count <= 4)
        }
        precondition(started == paths && !plan.hasPending)
        plan.offer(paths, now: now + .seconds(5))
        precondition(!plan.hasPending)
        plan.offer(paths, now: now + .seconds(6))
        let current = plan.takeAvailable()
        precondition(current == Array(paths.prefix(4)))
        plan.prioritize(current[0])
        plan.prioritize(current[0])
        precondition(plan.takeAvailable().isEmpty)
        plan.finish(current[0], successful: true, now: now + .seconds(6))
        precondition(plan.takeAvailable() == [current[0]], "settled turn abandons neither a refresh nor reserved slots")

        var failed = T3WorkingTreeRefreshPlan()
        failed.offer([paths[0]], now: now)
        precondition(failed.takeAvailable() == [paths[0]])
        failed.finish(paths[0], successful: false, now: now)
        failed.offer([paths[0]], now: now + .seconds(1))
        precondition(!failed.hasPending)
        failed.offer([paths[0]], now: now + .seconds(2))
        precondition(failed.takeAvailable() == [paths[0]])
        let oldAttempts = (32 + 1) * paths.count
        print("working-tree burst: \(oldAttempts) legacy scheduled reads vs \(started.count) bounded reads; peak \(current.count)")
    }

    private static func orderedHistoryPages() {
        func row(_ id: String, _ ordinal: Int?, text: String = "data") -> CodeJSONValue {
            var row: [String: CodeJSONValue] = ["id": .string(id), "text": .string(text)]
            if let ordinal { row["ordinal"] = .int(ordinal) }
            return .object(row)
        }
        var items: [String: CodeJSONValue] = [:]
        var order: [String] = []
        T3TurnItemOrder.snapshot([
            row("later", 8), row("live", 5, text: "new"), row("without-ordinal", nil)
        ], items: &items, order: &order)
        precondition(order == ["live", "later", "without-ordinal"])
        let added = T3TurnItemOrder.mergePage([
            row("equal-first", 5), row("older", 1), row("live", 5, text: "old"),
            row("equal-second", 5), row("older", 2), row("remaining", nil)
        ], items: &items, order: &order)
        precondition(added == ["equal-first", "older", "equal-second", "remaining"])
        precondition(order == ["older", "live", "equal-first", "equal-second", "later", "without-ordinal", "remaining"])
        precondition(items["live"]?.t3String("text") == "new" && items["older"]?.t3Int("ordinal") == 1)
        T3TurnItemOrder.upsert(row("later", 0), items: &items, order: &order)
        T3TurnItemOrder.upsert(row("equal-first", 5, text: "live edit"), items: &items, order: &order)
        precondition(order == ["later", "older", "live", "equal-first", "equal-second", "without-ordinal", "remaining"])
        precondition(items["equal-first"]?.t3String("text") == "live edit")
    }

    private static func queueMovesAndVisibility() {
        let ids = ["first", "middle", "last"]
        precondition(T3QueueChange.destination("middle", up: true, queue: ids) == .string("first"))
        precondition(T3QueueChange.destination("middle", up: false, queue: ids) == .null)
        precondition(T3QueueChange.destination("first", up: false, queue: ids) == .string("last"))
        precondition(T3QueueChange.destination("last", up: false, queue: ids) == nil)
        precondition(T3QueueChange.destination("removed", up: true, queue: ids) == nil)
        let queued = CodeJSONValue.object(["status": .string("queued")])
        let cancelled = CodeJSONValue.object(["status": .string("cancelled")])
        let running = CodeJSONValue.object(["status": .string("running")])
        let user = CodeJSONValue.object(["type": .string("user_message"), "inputIntent": .string("queued_turn")])
        let raw = CodeJSONValue.object(["role": .string("user")])
        precondition(T3QueueChange.hidesQueuedInput(user, run: queued, isTurnItem: true))
        precondition(T3QueueChange.hidesQueuedInput(user, run: cancelled, isTurnItem: true))
        precondition(!T3QueueChange.hidesQueuedInput(user, run: running, isTurnItem: true))
        precondition(T3QueueChange.hidesQueuedInput(raw, run: cancelled, isTurnItem: false))
        precondition(!T3QueueChange.hidesQueuedInput(raw, run: .object([
            "status": .string("cancelled"), "startedAt": .string("fixture")
        ]), isTurnItem: false))

        func userItem(_ id: String, message: String) -> CodeTimelineItem {
            CodeTimelineItem(id: id, role: "user", text: "same prompt", thinking: "",
                             model: nil, durationMs: nil, tokensBefore: nil, sourceClient: "fixture",
                             timestamp: "", toolCall: nil, runId: "same-run", originMessageID: message)
        }
        var groups = CodeTimelineGroup.build(from: [userItem("first-fallback", message: "msg-1"),
                                                     userItem("second", message: "msg-2")])
        var index = CodeTimelineGroupIndex(groups: groups)
        precondition(index.offset(forMessageID: "msg-1") == 0 && index.offset(forMessageID: "msg-2") == 1)
        precondition(index.replace(userItem("turn-item", message: "msg-1"), at: 0, groups: &groups))
        precondition(index.offset(for: "first-fallback") == nil && index.offset(for: "turn-item") == 0)
        precondition(index.offset(forMessageID: "msg-1") == 0 && index.offset(forMessageID: "msg-2") == 1)
    }

    private static func sparseShell() throws {
        var cursor = T3ShellCursor()
        cursor.install(11)
        precondition(!cursor.accepts(11) && !cursor.accepts(10) && cursor.accepts(nil))
        cursor.accept(17) // heartbeat skips unrelated events
        precondition(!cursor.accepts(16) && cursor.sequence == 17)
        cursor.requireSnapshot()
        cursor.accept(19)
        precondition(cursor.sequence == 17 && !cursor.accepts(20))
        cursor.install(24)
        cursor.accept(25)
        precondition(cursor.sequence == 25 && !cursor.awaitingSnapshot)
        var full: CodeJSONValue = .object([
            "id": .string("thread"), "title": .string("fixture"), "modelSelection": .object(["model": .string("fixture")]),
            "snoozedUntil": .string("2026-12-15T10:00:00Z"), "latestVisibleMessage": .object([
                "text": .string(String(repeating: "A settled long preview. ", count: 96))
            ])
        ])
        let encoder = JSONEncoder()
        var fullBytes = 0, patchBytes = 0
        for position in 0..<120 {
            let patch = CodeJSONValue.object(["title": .string("Revision \(position)"), "snoozedUntil": .null])
            guard let updated = T3ShellWire.applyPatch(patch, base: full, id: "thread") else {
                preconditionFailure("compatible sparse patch expected")
            }
            precondition(updated.t3String("title") == "Revision \(position)")
            precondition(updated.objectValue?["snoozedUntil"] == .null)
            precondition(updated.field("modelSelection") == full.field("modelSelection"))
            precondition(updated.field("latestVisibleMessage") == full.field("latestVisibleMessage"))
            let whole = CodeJSONValue.object(["kind": .string("thread.updated"), "thread": updated,
                                               "location": .string("active"), "sequence": .int(position)])
            let sparse = CodeJSONValue.object(["kind": .string("thread.patched"), "threadId": .string("thread"),
                                                "patch": patch, "location": .string("active"), "sequence": .int(position)])
            fullBytes += try encoder.encode(whole).count
            patchBytes += try encoder.encode(sparse).count
            full = updated
        }
        precondition(patchBytes < fullBytes && T3ShellWire.applyPatch(.object(["id": .string("other")]), base: full, id: "thread") == nil)
        print("sparse shell replay: 120 matched rows, full \(fullBytes) bytes, sparse \(patchBytes) bytes")
    }

    private static func fileQuoteContext() throws {
        let file = "outside\r\nvar emoji = \"🧪\"\r\nprint(emoji)\r\nnot quoted"
        let input = file as NSString
        let begin = input.range(of: "🧪").location
        let end = NSMaxRange(input.range(of: "print"))
        let range = NSRange(location: begin, length: end - begin)
        guard let quote = CodeFileQuote.select(relativePath: "src/test[fixture].swift", source: file, range: range) else {
            preconditionFailure("expected one source excerpt")
        }
        precondition(quote.firstLine == 2 && quote.lastLine == 3)
        precondition(quote.excerpt == "var emoji = \"🧪\"\r\nprint(emoji)")
        precondition(!quote.label.contains("[") && !quote.label.contains("]"))
        precondition(CodeFileQuote.select(relativePath: "../test.swift", source: file, range: range) == nil)
        precondition(CodeFileQuote.select(relativePath: "/Users/fixture/test.swift", source: file, range: range) == nil)
        precondition(CodeFileQuote.select(relativePath: "src/test.swift", source: file,
                                          range: NSRange(location: begin, length: 0)) == nil)
        let long = String(repeating: "x", count: CodeFileQuote.excerptUTF16Limit + 3)
        precondition(CodeFileQuote.select(relativePath: "src/large", source: long, range: NSRange(location: 0, length: 1)) == nil)

        let entry = CodePendingSubmission(sessionID: "thread", text: "", mode: "queue", fileQuotes: [quote])
        let sent = T3MessageSubmission.payload(for: entry)!
        let context = sent.field("context")
        let record = context?.t3Array("records").first
        precondition(sent.t3String("text") == quote.reference && sent.t3Array("attachments").isEmpty)
        precondition(context?.t3Int("version") == 1 && record?.t3String("kind") == "review-comment")
        precondition(record?.t3String("filePath") == "src/test[fixture].swift")
        precondition(record?.t3Int("startIndex") == 1 && record?.t3Int("endIndex") == 2)
        precondition(record?.t3String("diff") == quote.excerpt)
        let line = CodeFileQuote.displayText(sent.t3String("text") ?? "", context: context)
        precondition(line.hasPrefix("文件摘录：") && !line.contains("t3-context:"))
        var restored = try JSONDecoder().decode(CodePendingSubmission.self, from: JSONEncoder().encode(entry))
        restored.restoreForDelivery()
        precondition(T3MessageSubmission.payload(for: restored) == sent, "retry changes neither the quote nor its message ID")
        restored.fileQuotes?.append(quote)
        precondition(T3MessageSubmission.payload(for: restored) == nil, "duplicate context IDs cannot be submitted")
    }

    private static func bulkTriagePolicy() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let row: [String: CodeJSONValue] = [
            "id": .string("safe"), "status": .string("idle"), "latestRunCompletedAt": .string("2026-12-01T00:00:00Z")
        ]
        func payload(_ action: CodeBulkTriage, _ extra: [String: CodeJSONValue] = [:]) -> CodeJSONValue? {
            action.payload(for: .object(row.merging(extra) { _, newer in newer }), id: "safe", now: now)
        }
        precondition(payload(.settle)?.t3String("type") == "thread.settle")
        precondition(payload(.settle, ["activeRunId": .string("busy")]) == nil)
        let nestedRunning: [String: CodeJSONValue] = ["runtime": .object(["status": .string("running")])]
        precondition(payload(.settle, nestedRunning) == nil)
        let running: CodeJSONValue = .object(row.merging(nestedRunning) { _, actual in actual })
        precondition(T3ShellRuntime.effectiveStatus(row: running) == "running")
        precondition(T3ShellRuntime.isRunning(row: running))
        var blocked = running.objectValue ?? [:]
        blocked["blockedOnThreadWait"] = .bool(true)
        precondition(!T3ShellRuntime.isRunning(row: .object(blocked)))
        blocked["blockedOnThreadWait"] = .bool(false)
        blocked["pendingRuntimeRequest"] = .object(["kind": .string("user_input")])
        precondition(!T3ShellRuntime.isRunning(row: .object(blocked)))
        precondition(payload(.settle, ["pendingBackgroundTasks": .array([.object(["id": .string("busy")])])]) == nil)
        precondition(payload(.snooze(now.addingTimeInterval(3600)), ["group": .object(["id": .string("other")])]) == nil)
        precondition(payload(.snooze(now)) == nil)
        precondition(payload(.markUnread)?.t3String("type") == "thread.mark-unread")
        precondition(payload(.markUnread, ["latestRunCompletedAt": .null]) == nil)
        precondition(payload(.markUnread, ["latestRunQuiet": .bool(true)]) == nil)
        precondition(payload(.markUnread, ["archivedAt": .string("archived")]) == nil)
        precondition(CodeBulkTriage.safeIdleProjection(.object(["runs": .array([])])))
        precondition(!CodeBulkTriage.safeIdleProjection(.object(["runs": .array([.object(["status": .string("queued")])])])))
        precondition(!CodeBulkTriage.safeIdleProjection(.object([
            "runs": .array([]), "runtimeRequests": .array([.object(["status": .string("pending")])])
        ])))
        precondition(!CodeBulkTriage.safeIdleProjection(.object([:])))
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

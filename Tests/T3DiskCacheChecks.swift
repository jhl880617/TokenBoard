import Foundation

@main
struct T3DiskCacheChecks {
    static func main() async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("t3-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? files.removeItem(at: root) }
        try await verifyOlderRecord(root: root)
        let a = CodeDiskCache(host: "fixture-a", storageRoot: root)
        let b = CodeDiskCache(host: "fixture-b", storageRoot: root)
        let id = "one"
        let old = "2026-12-16T01:00:00.000Z", next = "2026-12-16T02:00:00.000Z"
        await a.saveSession(record(id, time: old, count: 605))
        check(await a.isSessionFresh(id: id, updatedAt: old))
        check(!(await b.isSessionFresh(id: id, updatedAt: old)))
        check(await b.loadSession(id: id) == nil)
        let capped = await a.loadSession(id: id)
        check(capped?.hasMoreHistory == true && capped?.timeline.count == 600)
        check(capped?.timeline.first?.id == "item-5" && capped?.timeline.last?.id == "item-604")
        let cacheRoot = root.appendingPathComponent("TokenBoardCodeCache").appendingPathComponent(a.scope)
        let manifest = cacheRoot.appendingPathComponent("manifest.json")
        let sessionFile = try files.contentsOfDirectory(at: cacheRoot.appendingPathComponent("sessions"),
                                                       includingPropertiesForKeys: nil).first!
        let marker = Date(timeIntervalSince1970: 12_345)
        try files.setAttributes([.modificationDate: marker], ofItemAtPath: manifest.path)
        await a.saveSession(record(id, time: old, count: 1))
        let unchanged = try manifest.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        check(unchanged == marker, "an unchanged successful revision must not rewrite the whole manifest")

        // A blocker turns a normal atomic write into an ordinary filesystem failure.
        // Restore just the previous file afterwards: the marker must still be old.
        let savedPrevious = root.appendingPathComponent("previous.json")
        try files.moveItem(at: sessionFile, to: savedPrevious)
        try files.createDirectory(at: sessionFile, withIntermediateDirectories: true)
        await a.saveSession(record(id, time: next, count: 2))
        try files.removeItem(at: sessionFile)
        try files.moveItem(at: savedPrevious, to: sessionFile)
        check(!(await a.isSessionFresh(id: id, updatedAt: next)), "a failed save cannot claim the new revision")
        check(await a.loadSession(id: id)?.updatedAt == old)

        try Data("still being repaired".utf8).write(to: sessionFile, options: .atomic)
        check(await a.loadSession(id: id) == nil)
        check(!(await a.isSessionFresh(id: id, updatedAt: old)))
        let reopened = CodeDiskCache(host: "fixture-a", storageRoot: root)
        check(!(await reopened.isSessionFresh(id: id, updatedAt: old)), "bad marker was invalidated on disk")
        await reopened.saveSession(record(id, time: next, count: 2))
        check(await reopened.isSessionFresh(id: id, updatedAt: next))
        check(await reopened.loadSession(id: id)?.timeline.count == 2)

        // When the record succeeded but its manifest could not be written,
        // another save of the same timestamp must retry the dirty marker.
        try files.removeItem(at: manifest)
        try files.createDirectory(at: manifest, withIntermediateDirectories: true)
        await reopened.saveSession(record(id, time: old, count: 1))
        try files.removeItem(at: manifest)
        await reopened.saveSession(record(id, time: old, count: 1))
        let final = CodeDiskCache(host: "fixture-a", storageRoot: root)
        check(await final.isSessionFresh(id: id, updatedAt: old))
        check(!(await final.isSessionFresh(id: id, updatedAt: next)))
        await final.removeSession(id: id)
        check(await final.loadSession(id: id) == nil)
        print("Code disk cache: scope, cap, no redundant manifest write, failed writes, corrupt entries, repair and reopen passed")
    }

    private static func verifyOlderRecord(root: URL) async throws {
        let cache = CodeDiskCache(host: "fixture-before-omission-flags", storageRoot: root)
        var event = record("cached-before-update", time: "2026-12-16T09:00:00.000Z", count: 1)
        event.timeline[0].toolCall = .init(id: "tool", name: "ordinary fixture", kind: "command", summary: "",
                                          arguments: nil, output: "available offline", isError: false,
                                          status: "done", durationMs: nil)
        await cache.saveSession(event)
        let directory = root.appendingPathComponent("TokenBoardCodeCache").appendingPathComponent(cache.scope)
            .appendingPathComponent("sessions")
        let file = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first!
        var old = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var timeline = old["timeline"] as! [[String: Any]]
        timeline[0]["isContentOmitted"] = nil
        var tool = timeline[0]["toolCall"] as! [String: Any]
        tool["isContentOmitted"] = nil
        timeline[0]["toolCall"] = tool
        old["timeline"] = timeline
        try JSONSerialization.data(withJSONObject: old).write(to: file, options: .atomic)
        let reloaded = await cache.loadSession(id: event.sessionId)?.timeline.first
        check(reloaded?.text == event.timeline[0].text && reloaded?.toolCall?.output == "available offline",
              "the app update must not invalidate a previously readable offline conversation")
        check(reloaded?.isContentOmitted == false && reloaded?.toolCall?.isContentOmitted == false)

        event.timeline[0].isContentOmitted = true
        event.timeline[0].toolCall?.isContentOmitted = true
        await cache.saveSession(event)
        let updated = await cache.loadSession(id: event.sessionId)?.timeline.first
        check(updated?.isContentOmitted == true && updated?.toolCall?.isContentOmitted == true)
    }

    private static func record(_ id: String, time: String, count: Int) -> CodeCachedSessionRecord {
        let timeline = (0..<count).map {
            CodeTimelineItem(id: "item-\($0)", role: "assistant", text: "fixture \($0)", thinking: "",
                             model: nil, durationMs: nil, tokensBefore: nil, sourceClient: "fixture",
                             timestamp: time, toolCall: nil)
        }
        return CodeCachedSessionRecord(sessionId: id, updatedAt: time, session: nil, timeline: timeline,
                                       hasMoreHistory: false, savedAt: Date())
    }

    private static func check(_ condition: Bool, _ message: String = "Code disk cache check",
                              file: StaticString = #file, line: UInt = #line) {
        precondition(condition, message, file: file, line: line)
    }
}

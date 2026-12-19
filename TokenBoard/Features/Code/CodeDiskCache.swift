import CryptoKit
import Foundation

struct CodeCachedIndexSnapshot: Codable, Sendable {
    var sessions: [CodeSessionSummary]
    var projects: [CodeProject]
    var archivedSessions: [CodeSessionSummary]
    var scheduledTasks: [CodeScheduledTask]
    var hostStatus: CodeHostStatus? = nil
    // 模型及收藏只从当前主机配置读取，旧索引里的同名字段由解码器忽略。
    var savedAt: Date
}

struct CodeCachedSessionRecord: Codable, Sendable {
    let sessionId: String
    var updatedAt: String
    var session: CodeSessionSummary?
    var timeline: [CodeTimelineItem]
    var hasMoreHistory: Bool
    var savedAt: Date
}

/// Code 模块本地持久缓存（200 MB LRU 上限），支持断联离线浏览与后台异步预加载。
actor CodeDiskCache {
    nonisolated let scope: String
    private let storageRoot: URL?

    init(host: String, storageRoot: URL? = nil) {
        scope = Self.hashedKey(host)
        self.storageRoot = storageRoot
    }

    static let maxDiskBytes: Int64 = 200 * 1024 * 1024
    static let trimTargetBytes: Int64 = 160 * 1024 * 1024
    static let maxTimelineItemsPerSession = 600

    static var baseCacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TokenBoardCodeCache", isDirectory: true)
    }

    static func totalCacheSizeBytes() -> Int64 {
        MediaDiskCache.directorySizeBytes(at: baseCacheDirectory)
    }

    static func clearAllCaches() {
        let manager = FileManager.default
        try? manager.removeItem(at: baseCacheDirectory)
        try? manager.createDirectory(at: baseCacheDirectory, withIntermediateDirectories: true)
    }

    private var rootDirectory: URL {
        let base = storageRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TokenBoardCodeCache", isDirectory: true).appendingPathComponent(scope, isDirectory: true)
    }

    private var indexURL: URL { rootDirectory.appendingPathComponent("index.json") }
    private var manifestURL: URL { rootDirectory.appendingPathComponent("manifest.json") }
    private var sessionsDirectory: URL { rootDirectory.appendingPathComponent("sessions", isDirectory: true) }
    private var attachmentsDirectory: URL { rootDirectory.appendingPathComponent("attachments", isDirectory: true) }

    private var directoriesPrepared = false
    private var sessionUpdatedAtManifest: [String: String]?
    private var manifestNeedsWrite = false
    private var writesSinceLastTrim = 0

    func loadIndex() -> CodeCachedIndexSnapshot? {
        guard let data = try? Data(contentsOf: indexURL) else { return nil }
        return try? JSONDecoder().decode(CodeCachedIndexSnapshot.self, from: data)
    }

    func saveIndex(_ snapshot: CodeCachedIndexSnapshot) {
        prepareDirectoriesIfNeeded()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    func isSessionFresh(id: String, updatedAt: String) -> Bool {
        loadManifestIfNeeded()
        guard let cached = sessionUpdatedAtManifest?[id], !cached.isEmpty else { return false }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sessionFileURL(id: id).path, isDirectory: &directory),
              !directory.boolValue else {
            forgetSessionFreshness(id)
            return false
        }
        return cached >= updatedAt
    }

    func loadSession(id: String) -> CodeCachedSessionRecord? {
        prepareDirectoriesIfNeeded()
        loadManifestIfNeeded()
        let url = sessionFileURL(id: id)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(CodeCachedSessionRecord.self, from: data),
              record.sessionId == id else {
            forgetSessionFreshness(id)
            return nil
        }
        touchModificationDate(at: url)
        rememberSessionFreshness(id, updatedAt: record.updatedAt)
        return record
    }

    func saveSession(_ record: CodeCachedSessionRecord) {
        prepareDirectoriesIfNeeded()
        loadManifestIfNeeded()
        var trimmed = record
        if trimmed.timeline.count > Self.maxTimelineItemsPerSession {
            trimmed.timeline = Array(trimmed.timeline.suffix(Self.maxTimelineItemsPerSession))
            trimmed.hasMoreHistory = true
        }
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        let url = sessionFileURL(id: record.sessionId)
        // A failed write must never mark the previous file as the new revision.
        do { try data.write(to: url, options: .atomic) }
        catch { return }
        rememberSessionFreshness(record.sessionId, updatedAt: trimmed.updatedAt)
        writesSinceLastTrim += 1
        if writesSinceLastTrim >= 8 {
            writesSinceLastTrim = 0
            trimIfNeeded()
        }
    }

    func removeSession(id: String) {
        prepareDirectoriesIfNeeded()
        loadManifestIfNeeded()
        try? FileManager.default.removeItem(at: sessionFileURL(id: id))
        forgetSessionFreshness(id)
    }

    func loadAttachment(id: String) -> Data? {
        prepareDirectoriesIfNeeded()
        let url = attachmentFileURL(id: id)
        guard let data = try? Data(contentsOf: url) else { return nil }
        touchModificationDate(at: url)
        return data
    }

    func saveAttachment(id: String, data: Data) {
        prepareDirectoriesIfNeeded()
        guard Int64(data.count) <= Self.maxDiskBytes / 4 else { return }
        let url = attachmentFileURL(id: id)
        try? data.write(to: url, options: .atomic)
        writesSinceLastTrim += 1
        if writesSinceLastTrim >= 8 {
            writesSinceLastTrim = 0
            trimIfNeeded()
        }
    }

    func trimIfNeeded() {
        let manager = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var entries: [(url: URL, size: Int64, mtime: Date)] = []
        var totalSize: Int64 = 0

        for directory in [sessionsDirectory, attachmentsDirectory] {
            guard let urls = try? manager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in urls {
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isRegularFile == true else { continue }
                let size = Int64(values.fileSize ?? 0)
                let mtime = values.contentModificationDate ?? .distantPast
                entries.append((url, size, mtime))
                totalSize += size
            }
        }

        guard totalSize > Self.maxDiskBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard totalSize > Self.trimTargetBytes else { break }
            try? manager.removeItem(at: entry.url)
            totalSize -= entry.size
        }
    }

    // MARK: - Helpers

    private func prepareDirectoriesIfNeeded() {
        guard !directoriesPrepared else { return }
        let manager = FileManager.default
        for dir in [rootDirectory, sessionsDirectory, attachmentsDirectory] {
            try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var rootValues = URLResourceValues()
        rootValues.isExcludedFromBackup = true
        var mutableRoot = rootDirectory
        try? mutableRoot.setResourceValues(rootValues)
        directoriesPrepared = true
    }

    private func loadManifestIfNeeded() {
        guard sessionUpdatedAtManifest == nil else { return }
        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            sessionUpdatedAtManifest = decoded
        } else {
            sessionUpdatedAtManifest = [:]
        }
    }

    private func rememberSessionFreshness(_ id: String, updatedAt: String) {
        if sessionUpdatedAtManifest?[id] != updatedAt {
            sessionUpdatedAtManifest?[id] = updatedAt
            manifestNeedsWrite = true
        }
        persistManifestIfNeeded()
    }

    private func forgetSessionFreshness(_ id: String) {
        if sessionUpdatedAtManifest?.removeValue(forKey: id) != nil { manifestNeedsWrite = true }
        persistManifestIfNeeded()
    }

    private func persistManifestIfNeeded() {
        guard manifestNeedsWrite, let manifest = sessionUpdatedAtManifest,
              let data = try? JSONEncoder().encode(manifest) else { return }
        do {
            try data.write(to: manifestURL, options: .atomic)
            manifestNeedsWrite = false
        } catch {
            // A later load/save can retry; don't pretend the disk marker moved.
        }
    }

    private func sessionFileURL(id: String) -> URL {
        sessionsDirectory.appendingPathComponent("\(Self.hashedKey(id)).json")
    }

    private func attachmentFileURL(id: String) -> URL {
        attachmentsDirectory.appendingPathComponent("\(Self.hashedKey(id)).bin")
    }

    private func touchModificationDate(at url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func hashedKey(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

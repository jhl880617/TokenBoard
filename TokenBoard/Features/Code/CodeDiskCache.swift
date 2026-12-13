import CryptoKit
import Foundation

struct CodeCachedIndexSnapshot: Codable, Sendable {
    var sessions: [CodeSessionSummary]
    var projects: [CodeProject]
    var archivedSessions: [CodeSessionSummary]
    var scheduledTasks: [CodeScheduledTask]
    var hostStatus: CodeHostStatus? = nil
    var availableModels: [CodeModelOption]? = nil
    var favoriteModels: [CodeFavoriteModel]? = nil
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
    static let shared = CodeDiskCache()

    static let maxDiskBytes: Int64 = 200 * 1024 * 1024
    static let trimTargetBytes: Int64 = 160 * 1024 * 1024
    static let maxTimelineItemsPerSession = 600

    private static var rootDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("TokenBoardCodeCache", isDirectory: true)
    }

    private static var indexURL: URL { rootDirectory.appendingPathComponent("index.json") }
    private static var manifestURL: URL { rootDirectory.appendingPathComponent("manifest.json") }
    private static var sessionsDirectory: URL { rootDirectory.appendingPathComponent("sessions", isDirectory: true) }
    private static var attachmentsDirectory: URL { rootDirectory.appendingPathComponent("attachments", isDirectory: true) }

    private var directoriesPrepared = false
    private var sessionUpdatedAtManifest: [String: String]?
    private var writesSinceLastTrim = 0

    /// 冷启动阶段同步读取索引快照（约几十 KB），让已缓存在本地的会话与项目列表零白屏立即出现。
    nonisolated static func loadIndexSync() -> CodeCachedIndexSnapshot? {
        guard let data = try? Data(contentsOf: indexURL) else { return nil }
        return try? JSONDecoder().decode(CodeCachedIndexSnapshot.self, from: data)
    }

    func saveIndex(_ snapshot: CodeCachedIndexSnapshot) {
        prepareDirectoriesIfNeeded()
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: Self.indexURL, options: .atomic)
    }

    func isSessionFresh(id: String, updatedAt: String) -> Bool {
        loadManifestIfNeeded()
        guard let cached = sessionUpdatedAtManifest?[id], !cached.isEmpty else { return false }
        let exists = FileManager.default.fileExists(atPath: sessionFileURL(id: id).path)
        if !exists {
            sessionUpdatedAtManifest?.removeValue(forKey: id)
            return false
        }
        return cached >= updatedAt
    }

    func loadSession(id: String) -> CodeCachedSessionRecord? {
        prepareDirectoriesIfNeeded()
        loadManifestIfNeeded()
        let url = sessionFileURL(id: id)
        guard let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(CodeCachedSessionRecord.self, from: data) else {
            return nil
        }
        touchModificationDate(at: url)
        sessionUpdatedAtManifest?[id] = record.updatedAt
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
        try? data.write(to: url, options: .atomic)
        sessionUpdatedAtManifest?[record.sessionId] = trimmed.updatedAt
        persistManifest()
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
        sessionUpdatedAtManifest?.removeValue(forKey: id)
        persistManifest()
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

        for directory in [Self.sessionsDirectory, Self.attachmentsDirectory] {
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
        for dir in [Self.rootDirectory, Self.sessionsDirectory, Self.attachmentsDirectory] {
            try? manager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var rootValues = URLResourceValues()
        rootValues.isExcludedFromBackup = true
        var mutableRoot = Self.rootDirectory
        try? mutableRoot.setResourceValues(rootValues)
        directoriesPrepared = true
    }

    private func loadManifestIfNeeded() {
        guard sessionUpdatedAtManifest == nil else { return }
        if let data = try? Data(contentsOf: Self.manifestURL),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            sessionUpdatedAtManifest = decoded
        } else {
            sessionUpdatedAtManifest = [:]
        }
    }

    private func persistManifest() {
        guard let manifest = sessionUpdatedAtManifest,
              let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: Self.manifestURL, options: .atomic)
    }

    private func sessionFileURL(id: String) -> URL {
        Self.sessionsDirectory.appendingPathComponent("\(Self.hashedKey(id)).json")
    }

    private func attachmentFileURL(id: String) -> URL {
        Self.attachmentsDirectory.appendingPathComponent("\(Self.hashedKey(id)).bin")
    }

    private func touchModificationDate(at url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    private static func hashedKey(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

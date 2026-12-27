import Foundation

/// 直连聊天仅保存在手机上。读写使用同一串行队列，读取失败不能当作空历史。
enum ClaudeChatLocalCache {
    private static let ioQueue = DispatchQueue(label: "com.tokenboard.chat.cache-io", qos: .utility)

    private static var cacheURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("claude_chat_cache.json")
    }

    static func load(from url: URL? = nil) async throws -> ClaudeChatCachePayload {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    let data = try Data(contentsOf: url ?? cacheURL)
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    continuation.resume(returning: try decoder.decode(ClaudeChatCachePayload.self, from: data))
                } catch CocoaError.fileReadNoSuchFile {
                    continuation.resume(returning: ClaudeChatCachePayload())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated(unsafe) static var pendingSaveWork: DispatchWorkItem?

    static func save(_ payload: ClaudeChatCachePayload, to destination: URL? = nil, immediately: Bool = false) {
        ioQueue.async {
            pendingSaveWork?.cancel()
            let work = DispatchWorkItem {
                pendingSaveWork = nil
                let url = destination ?? cacheURL
                let folder = url.deletingLastPathComponent()
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                guard let data = try? encoder.encode(payload) else { return }
                try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            if immediately {
                work.perform()
            } else {
                pendingSaveWork = work
                ioQueue.asyncAfter(deadline: .now() + .milliseconds(250), execute: work)
            }
        }
    }
}

extension ClaudeChatCachePayload {
    /// 本地恢复期间可以发消息、建项目。优先保留内存中已经变化的条目。
    mutating func mergeNewer(_ live: Self) {
        if let synced = live.sessionListSyncedAt { sessionListSyncedAt = synced }
        if !live.sessions.isEmpty {
            let changed = Set(live.sessions.map(\.id))
            sessions = live.sessions + sessions.filter { !changed.contains($0.id) }
            pendingFirstSessionIds?.subtract(changed)
        }
        if !live.messagesBySession.isEmpty {
            messagesBySession.merge(live.messagesBySession) { _, newer in newer }
        }
        if let options = live.sessionOptions, !options.isEmpty {
            sessionOptions = (sessionOptions ?? [:]).merging(options) { _, newer in newer }
        }
        if let created = live.projects, !created.isEmpty {
            let changed = Set(created.map(\.id))
            projects = created + (projects ?? []).filter { !changed.contains($0.id) }
        }
        if let pending = live.pendingFirstSessionIds, !pending.isEmpty {
            pendingFirstSessionIds = (pendingFirstSessionIds ?? []).union(pending)
        }
        if let profile = live.personalProfile { personalProfile = profile }
    }
}

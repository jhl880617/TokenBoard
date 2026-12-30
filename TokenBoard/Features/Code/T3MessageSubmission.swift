import Foundation

/// The same user action must have the same IDs and wire intent after reconnect or app restart.
enum T3MessageSubmission {
    static func payload(for entry: CodePendingSubmission) -> CodeJSONValue? {
        let quotes = entry.fileQuotes ?? []
        guard entry.deliveryProtocol == 1, !entry.sessionID.isEmpty,
              quotes.count <= CodeFileQuote.limitPerMessage, quotes.allSatisfy(\.isValid),
              Set(quotes.map(\.id)).count == quotes.count,
              !entry.text.isEmpty || !entry.attachments.isEmpty || !quotes.isEmpty else { return nil }
        let text = ([entry.text].filter { !$0.isEmpty } + quotes.map(\.reference)).joined(separator: "\n\n")
        let id = entry.id.uuidString.lowercased()
        var attachments: [CodeJSONValue] = []
        for attachment in entry.attachments {
            guard let uploadedId = attachment.uploadedAttachmentId, !uploadedId.isEmpty else { return nil }
            let size = attachment.uploadedSizeBytes ?? Data(base64Encoded: attachment.dataBase64)?.count ?? 0
            attachments.append(.object([
                "type": .string(attachment.kind == "image" ? "image" : "file"),
                "id": .string(uploadedId),
                "name": .string(attachment.name),
                "mimeType": .string(attachment.mimeType),
                "sizeBytes": .int(size),
            ]))
        }

        var payload: [String: CodeJSONValue] = [
            "commandId": .string("tokenboard:send:" + id),
            "type": .string("message.dispatch"),
            "createdBy": .string("user"),
            "creationSource": .string("mobile"),
            "threadId": .string(entry.sessionID),
            "messageId": .string(id),
            "text": .string(text),
            "attachments": .array(attachments),
            "dispatchMode": .object(["type": .string(entry.mode == "queue" ? "queue_after_active" : "start_immediately")]),
        ]
        if !quotes.isEmpty {
            payload["context"] = .object(["version": .int(1), "records": .array(quotes.map(\.record))])
        }
        switch entry.mode {
        case "queue", "start":
            break
        case "steer", "restart":
            payload["deliveryIntent"] = .string(entry.mode)
        default:
            // T3, not a potentially stale shell row, decides how to deliver Auto.
            payload["deliveryIntent"] = .string("auto")
        }
        let firstLine = entry.text.split(whereSeparator: \.isNewline).first
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        let seed = firstLine.isEmpty ? (entry.attachments.first?.name ?? quotes.first?.label ?? "") : firstLine
        if !seed.isEmpty {
            // The server only uses the seed for a first message in an unnamed thread.
            payload["titleSeed"] = .string(seed.count > 80 ? String(seed.prefix(79)) + "…" : seed)
        }
        return .object(payload)
    }
}

/// Do not evict unacknowledged user messages as part of the disposable timeline cache.
enum T3OutboxJournal {
    struct Snapshot: Codable {
        var entries: [CodePendingSubmission]
        var drafts: [String: [CodeAttachmentUpload]]
    }

    static func fileURL(scope: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBoardCodeOutbox", isDirectory: true)
            .appendingPathComponent(scope + ".json")
    }

    static func load(at url: URL) throws -> [CodePendingSubmission]? {
        try loadSnapshot(at: url)?.entries
    }

    static func loadSnapshot(at url: URL) throws -> Snapshot? {
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            if let old = try? decoder.decode([CodePendingSubmission].self, from: data) {
                return Snapshot(entries: old, drafts: [:])
            }
            return try decoder.decode(Snapshot.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    static func save(_ entries: [CodePendingSubmission], drafts: [String: [CodeAttachmentUpload]] = [:], at url: URL) throws {
        let data = drafts.isEmpty ? try JSONEncoder().encode(entries)
            : try JSONEncoder().encode(Snapshot(entries: entries, drafts: drafts))
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? protectedDirectory.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}

enum T3FileQuoteDraftJournal {
    static func fileURL(scope: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBoardQuoteDrafts", isDirectory: true)
            .appendingPathComponent(scope + ".json")
    }

    static func load(scope: String) -> [String: [CodeFileQuote]] {
        let url = fileURL(scope: scope)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 3_000_000,
              let data = try? Data(contentsOf: url), data.count <= 3_000_000,
              let drafts = try? JSONDecoder().decode([String: [CodeFileQuote]].self, from: data) else { return [:] }
        return drafts.mapValues { Array($0.filter(\.isValid).prefix(CodeFileQuote.limitPerMessage)) }
    }

    static func save(_ drafts: [String: [CodeFileQuote]], scope: String) throws {
        let url = fileURL(scope: scope)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(drafts)
        guard data.count <= 3_000_000 else { throw CocoaError(.fileWriteOutOfSpace) }
        #if os(iOS)
        var location = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? location.setResourceValues(values)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}

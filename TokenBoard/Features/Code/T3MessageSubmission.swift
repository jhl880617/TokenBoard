import Foundation

/// The same user action must have the same IDs and wire intent after reconnect or app restart.
enum T3MessageSubmission {
    static func payload(for entry: CodePendingSubmission) -> CodeJSONValue? {
        guard entry.deliveryProtocol == 1, !entry.sessionID.isEmpty,
              !entry.text.isEmpty || !entry.attachments.isEmpty else { return nil }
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
            "text": .string(entry.text),
            "attachments": .array(attachments),
            "dispatchMode": .object(["type": .string(entry.mode == "queue" ? "queue_after_active" : "start_immediately")]),
        ]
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
        let seed = firstLine.isEmpty ? (entry.attachments.first?.name ?? "") : firstLine
        if !seed.isEmpty {
            // The server only uses the seed for a first message in an unnamed thread.
            payload["titleSeed"] = .string(seed.count > 80 ? String(seed.prefix(79)) + "…" : seed)
        }
        return .object(payload)
    }
}

/// Do not evict unacknowledged user messages as part of the disposable timeline cache.
enum T3OutboxJournal {
    static func fileURL(scope: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBoardCodeOutbox", isDirectory: true)
            .appendingPathComponent(scope + ".json")
    }

    static func load(at url: URL) throws -> [CodePendingSubmission]? {
        do {
            return try JSONDecoder().decode([CodePendingSubmission].self, from: Data(contentsOf: url))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    static func save(_ entries: [CodePendingSubmission], at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        var protectedDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? protectedDirectory.setResourceValues(values)
        try JSONEncoder().encode(entries).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try JSONEncoder().encode(entries).write(to: url, options: .atomic)
        #endif
    }
}

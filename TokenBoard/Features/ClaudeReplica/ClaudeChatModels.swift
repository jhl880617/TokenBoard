import Foundation
import CoreTransferable
import SwiftUI
import UniformTypeIdentifiers
import NaturalLanguage

struct ClaudePersonalProfile: Codable, Equatable, Sendable {
    var fullName = ""
    var nickname = ""
    var instructions = ""
    var avatar: Data?

    var initials: String {
        let words = fullName.split(whereSeparator: \.isWhitespace)
        if words.count > 1 {
            return words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        }
        return String((fullName.isEmpty ? nickname : fullName).prefix(2)).uppercased()
    }

    var cleaned: Self {
        var copy = self
        copy.fullName = fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.instructions = instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        return copy
    }
}

enum ClaudeReplicaMode: Hashable, Sendable {
    case chat
    case code
    case codeSession(String)
    case recent
    case projects
    case project(String, fromList: Bool = false)
    case usage

    var projectID: String? {
        if case .project(let id, _) = self { return id }
        return nil
    }

    var codeSessionID: String? {
        if case .codeSession(let id) = self { return id }
        return nil
    }

    var dockTab: ClaudeDockTab? {
        switch self {
        case .chat, .recent: .chat
        case .projects, .project: .projects
        case .usage: .usage
        case .code, .codeSession: .code
        }
    }
}

enum ClaudeDockTab: String, CaseIterable, Identifiable, Sendable {
    case chat
    case projects
    case usage
    case code

    static let orderPreferenceKey = "claudeDockTabOrder"
    static let hiddenPreferenceKey = "claudeDockHiddenTabs"
    static let defaultOrder: [ClaudeDockTab] = [.chat, .code, .usage, .projects]
    static var defaultOrderRaw: String { defaultOrder.map(\.rawValue).joined(separator: ",") }

    /// 消息与用量固定显示，仅项目与 Code 支持在设置里隐藏。
    var canHide: Bool {
        self != .chat && self != .usage
    }

    static func hiddenSet(raw: String) -> Set<ClaudeDockTab> {
        var set = Set<ClaudeDockTab>()
        for part in raw.split(separator: ",") {
            guard let tab = ClaudeDockTab(rawValue: String(part)), tab.canHide else { continue }
            set.insert(tab)
        }
        return set
    }

    /// 读取设置页里保存的顺序，缺失的标签补在末尾。
    static func ordered(raw: String) -> [ClaudeDockTab] {
        var result: [ClaudeDockTab] = []
        for part in raw.split(separator: ",") {
            guard let tab = ClaudeDockTab(rawValue: String(part)), !result.contains(tab) else { continue }
            result.append(tab)
        }
        for tab in allCases where !result.contains(tab) {
            result.append(tab)
        }
        return result
    }

    static func visibleTabs(orderRaw: String, hiddenRaw: String) -> [ClaudeDockTab] {
        let hidden = hiddenSet(raw: hiddenRaw)
        return ordered(raw: orderRaw).filter { !hidden.contains($0) }
    }

    var id: String { rawValue }

    var title: String {
        switch self {
        case .chat: "消息"
        case .projects: "项目"
        case .usage: "用量"
        case .code: "Code"
        }
    }

    var dockAssetName: String {
        switch self {
        case .chat: "SolarDockChat"
        case .projects: "SolarDockProjects"
        case .usage: "SolarDockUsage"
        case .code: "SolarDockCode"
        }
    }

    var dockLinearAssetName: String {
        switch self {
        case .chat: "SolarDockChatLinear"
        case .projects: "SolarDockProjectsLinear"
        case .usage: "SolarDockUsageLinear"
        case .code: "SolarDockCodeLinear"
        }
    }

    var rootMode: ClaudeReplicaMode {
        switch self {
        case .chat: .chat
        case .projects: .projects
        case .usage: .usage
        case .code: .code
        }
    }
}

struct ClaudeProjectFile: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var name: String
    var content: String
    var addedAt: Date
}

struct ClaudeChatProject: Identifiable, Codable, Sendable {
    let id: String
    var title: String
    var updatedAt: Date
    var isPinned = false
    var isArchived = false
    var description: String?
    var colorKey: String? = nil
    var instructions: String? = nil
    var files: [ClaudeProjectFile]? = nil
    var memories: [String]? = nil

    var projectColor: ClaudeProjectColor {
        colorKey.flatMap(ClaudeProjectColor.init(rawValue:)) ?? .fallback(for: id)
    }

    var accentColor: Color {
        projectColor.color
    }

    var resolvedFiles: [ClaudeProjectFile] { files ?? [] }
    var resolvedMemories: [String] { memories ?? [] }

    /// 汇总项目目标、指令、记忆与参考文件文本，供会话发送时注入系统上下文。
    var combinedPromptContext: String? {
        var sections: [String] = ["当前所属项目：\(title)"]
        var hasExtra = false
        if let desc = description?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            sections.append("项目目标：\n\(desc)")
            hasExtra = true
        }
        if let inst = instructions?.trimmingCharacters(in: .whitespacesAndNewlines), !inst.isEmpty {
            sections.append("项目指令：\n\(inst)")
            hasExtra = true
        }
        let memoryItems = resolvedMemories.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !memoryItems.isEmpty {
            let formatted = memoryItems.map { "- \($0)" }.joined(separator: "\n")
            sections.append("项目记忆：\n\(formatted)")
            hasExtra = true
        }
        if !resolvedFiles.isEmpty {
            var remainingBudget = 8000
            var fileBlocks: [String] = []
            for file in resolvedFiles {
                guard remainingBudget > 100 else { break }
                let snippet = String(file.content.prefix(min(remainingBudget, 3500)))
                remainingBudget -= snippet.count
                fileBlocks.append("【文件：\(file.name)】\n\(snippet)")
            }
            if !fileBlocks.isEmpty {
                sections.append("项目参考文件：\n" + fileBlocks.joined(separator: "\n\n"))
                hasExtra = true
            }
        }
        guard hasExtra else { return nil }
        return String(sections.joined(separator: "\n\n").prefix(12000))
    }
}

struct ClaudeProjectEditorRequest: Identifiable {
    let project: ClaudeChatProject?

    var id: String { project?.id ?? "new" }
}

struct ClaudeChatSession: Identifiable, Codable, Hashable, Sendable {
    let id: String
    var title: String
    var createdAt: Date
    var updatedAt: Date
    var isRunning: Bool? = nil

    init(id: String, title: String, createdAt: Date = Date(), updatedAt: Date = Date(), isRunning: Bool? = nil) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isRunning = isRunning
    }

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case createdAt
        case updatedAt
        case created_at
        case updated_at
        case isRunning
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "新对话"
        createdAt = Self.decodeDate(container, camel: .createdAt, snake: .created_at) ?? Date()
        updatedAt = Self.decodeDate(container, camel: .updatedAt, snake: .updated_at) ?? createdAt
        isRunning = try container.decodeIfPresent(Bool.self, forKey: .isRunning)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encodeIfPresent(isRunning, forKey: .isRunning)
    }

    private static func decodeDate(
        _ container: KeyedDecodingContainer<CodingKeys>,
        camel: CodingKeys,
        snake: CodingKeys
    ) -> Date? {
        if let date = try? container.decodeIfPresent(Date.self, forKey: camel) {
            return date
        }
        if let text = try? container.decodeIfPresent(String.self, forKey: camel),
           let parsed = ClaudeDateParser.parse(text) {
            return parsed
        }
        if let date = try? container.decodeIfPresent(Date.self, forKey: snake) {
            return date
        }
        if let text = try? container.decodeIfPresent(String.self, forKey: snake),
           let parsed = ClaudeDateParser.parse(text) {
            return parsed
        }
        return nil
    }
}

struct ClaudeChatSource: Codable, Equatable, Identifiable, Sendable {
    let url: URL
    var title: String?

    var id: URL { url }
    var host: String { url.host() ?? url.absoluteString }
    var label: String {
        guard let title, !title.isEmpty, title != url.absoluteString else { return host }
        return title
    }
    var isWebLink: Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return (scheme == "https" || scheme == "http") && url.host() != nil
    }

    private final class CachedSources: NSObject {
        let sources: [ClaudeChatSource]
        init(_ sources: [ClaudeChatSource]) { self.sources = sources }
    }

    nonisolated(unsafe) private static let markdownCache: NSCache<NSString, CachedSources> = {
        let cache = NSCache<NSString, CachedSources>()
        cache.countLimit = 256
        return cache
    }()

    static func fromMarkdown(_ markdown: String) -> [Self] {
        guard markdown.contains("](") || markdown.contains("http") else { return [] }
        let cacheable = markdown.utf16.count <= 65_536
        let key = cacheable ? (markdown as NSString) : nil
        if let key, let cached = markdownCache.object(forKey: key) {
            return cached.sources
        }
        guard let text = try? AttributedString(markdown: markdown) else {
            if let key { markdownCache.setObject(CachedSources([]), forKey: key) }
            return []
        }
        let sources: [Self] = text.runs.compactMap { run in
            guard let url = run.link else { return nil }
            return Self(url: url, title: String(text[run.range].characters))
        }
        if let key {
            markdownCache.setObject(CachedSources(sources), forKey: key)
        }
        return sources
    }
}

struct ClaudeChatAttachment: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case image
        case file
    }

    let id: String
    let kind: Kind
    let name: String
    let mimeType: String
    let sizeBytes: Int
    var dataBase64: String?
    var thumbnailBase64: String?
    var textContent: String?

    init(
        id: String = UUID().uuidString,
        kind: Kind,
        name: String,
        mimeType: String,
        sizeBytes: Int,
        dataBase64: String? = nil,
        thumbnailBase64: String? = nil,
        textContent: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.dataBase64 = dataBase64
        self.thumbnailBase64 = thumbnailBase64
        self.textContent = textContent
    }

    var isImage: Bool { kind == .image }

    var isPDF: Bool {
        mimeType.lowercased() == "application/pdf" || name.lowercased().hasSuffix(".pdf")
    }

    /// 持久化到缓存或历史记录时的轻量副本：去掉大体积原图/原文数据，仅保留缩略图与元信息。
    var persistedCopy: ClaudeChatAttachment {
        ClaudeChatAttachment(
            id: id,
            kind: kind,
            name: name,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            dataBase64: nil,
            thumbnailBase64: thumbnailBase64,
            textContent: nil
        )
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, sizeBytes)), countStyle: .file)
    }
}

struct ClaudeChatDetails: Codable, Equatable, Sendable {
    var thinkingSeconds: Int?
    var summary: [String]?
    var sources: [ClaudeChatSource]?
    var searchQueries: [String]?
    var contextTokens: Int?
    var contextWindow: Int?
    var attachments: [ClaudeChatAttachment]?
}

struct ClaudeActiveRun: Codable, Equatable, Sendable {
    let runId: String
    let sessionId: String?
    let assistantMessageId: String?
    let status: String
    let latestSeq: Int
    var content: String? = nil
    var thinking: String? = nil
    var details: ClaudeChatDetails? = nil
    var error: String? = nil
    var isRetry: Bool? = nil
}

struct ClaudeChatMessage: Identifiable, Codable, Equatable, Sendable {
    enum Role: String, Codable, Sendable {
        case user
        case assistant
    }

    let id: String
    var remoteID: String?
    var serverID: String { remoteID ?? id }
    let role: Role
    var content: String
    var thinking: String
    var createdAt: Date
    var isStreaming: Bool
    var errorMessage: String?
    var details: ClaudeChatDetails
    var attachments: [ClaudeChatAttachment]?

    init(
        id: String = UUID().uuidString,
        role: Role,
        content: String,
        thinking: String = "",
        createdAt: Date = Date(),
        isStreaming: Bool = false,
        errorMessage: String? = nil,
        details: ClaudeChatDetails = .init(),
        attachments: [ClaudeChatAttachment]? = nil
    ) {
        self.id = id
        self.role = role
        self.content = content
        self.thinking = thinking
        self.createdAt = createdAt
        self.isStreaming = isStreaming
        self.errorMessage = errorMessage
        self.details = details
        self.attachments = attachments
    }

    enum CodingKeys: String, CodingKey {
        case id
        case remoteID
        case role
        case content
        case thinking
        case details
        case attachments
        case createdAt
        case created_at
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString
        remoteID = try container.decodeIfPresent(String.self, forKey: .remoteID)
        let rawRole = try container.decodeIfPresent(String.self, forKey: .role) ?? "assistant"
        role = Role(rawValue: rawRole) ?? .assistant
        content = try container.decodeIfPresent(String.self, forKey: .content) ?? ""
        thinking = try container.decodeIfPresent(String.self, forKey: .thinking) ?? ""
        details = try container.decodeIfPresent(ClaudeChatDetails.self, forKey: .details) ?? .init()
        let decodedAttachments = try container.decodeIfPresent([ClaudeChatAttachment].self, forKey: .attachments)
        attachments = decodedAttachments ?? details.attachments
        if let d = try? container.decodeIfPresent(Date.self, forKey: .createdAt) {
            createdAt = d
        } else if let s = try? container.decodeIfPresent(String.self, forKey: .createdAt),
                  let d = ClaudeDateParser.parse(s) {
            createdAt = d
        } else if let s = try? container.decodeIfPresent(String.self, forKey: .created_at),
                  let d = ClaudeDateParser.parse(s) {
            createdAt = d
        } else {
            createdAt = Date()
        }
        isStreaming = false
        errorMessage = nil
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(remoteID, forKey: .remoteID)
        try container.encode(role.rawValue, forKey: .role)
        try container.encode(content, forKey: .content)
        try container.encode(thinking, forKey: .thinking)
        try container.encode(details, forKey: .details)
        try container.encodeIfPresent(attachments, forKey: .attachments)
        try container.encode(createdAt, forKey: .createdAt)
    }

    var resolvedAttachments: [ClaudeChatAttachment] {
        attachments ?? details.attachments ?? []
    }

    var sourceLinks: [ClaudeChatSource] {
        var seen = Set<URL>()
        return ((details.sources ?? []) + ClaudeChatSource.fromMarkdown(content))
            .filter { $0.isWebLink && seen.insert($0.url).inserted }
    }

    var thinkingHighlights: [String] {
        if let summary = details.summary, !summary.isEmpty { return summary }

        let text = String(thinking.suffix(2600))
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        var excerpts: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if sentence.count >= 8,
               !isStreaming || range.upperBound != text.endIndex || sentence.last.map("。！？.!?".contains) == true {
                excerpts.append(String(sentence.prefix(130)) + (sentence.count > 130 ? "…" : ""))
            }
            return true
        }
        return Array(excerpts.suffix(6))
    }
}

struct ClaudeSessionOptions: Codable, Sendable {
    var title: String?
    var isPinned = false
    var automaticTitlePending: Bool?
    var generatedTitle: ClaudeGeneratedTitle?
    var archived: Bool?
    var projectID: String?
}

struct ClaudeGeneratedTitle: Codable, Equatable, Sendable {
    let title: String
    let previousTitle: String
}

struct ClaudeChatCachePayload: Codable, Sendable {
    var sessions: [ClaudeChatSession]
    var messagesBySession: [String: [ClaudeChatMessage]]
    var updatedAt: Date
    var sessionListSyncedAt: Date?
    var sessionOptions: [String: ClaudeSessionOptions]?
    var projects: [ClaudeChatProject]?
    var resumeSessionId: String?
    var pendingFirstSessionIds: Set<String>?
    var personalProfile: ClaudePersonalProfile?

    init(
        sessions: [ClaudeChatSession] = [],
        messagesBySession: [String: [ClaudeChatMessage]] = [:],
        updatedAt: Date = Date(),
        sessionOptions: [String: ClaudeSessionOptions]? = nil,
        projects: [ClaudeChatProject]? = nil,
        sessionListSyncedAt: Date? = nil,
        resumeSessionId: String? = nil,
        pendingFirstSessionIds: Set<String>? = nil,
        personalProfile: ClaudePersonalProfile? = nil
    ) {
        self.sessions = sessions
        self.messagesBySession = messagesBySession
        self.updatedAt = updatedAt
        self.sessionOptions = sessionOptions
        self.projects = projects
        self.sessionListSyncedAt = sessionListSyncedAt
        self.resumeSessionId = resumeSessionId
        self.pendingFirstSessionIds = pendingFirstSessionIds
        self.personalProfile = personalProfile
    }
}

struct ClaudeChatMarkdownExport: Transferable {
    let title: String
    let messages: [ClaudeChatMessage]

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "md") ?? .plainText) { export in
            SentTransferredFile(try export.writeFile())
        }
    }

    private func writeFile() throws -> URL {
        let manager = FileManager.default
        let exports = manager.temporaryDirectory.appendingPathComponent("TokenBoardChatExports", isDirectory: true)
        let folder = exports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)

        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd-HHmm"
        let unsafe = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let sanitized = title.components(separatedBy: unsafe).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".-")))
        let basename = String(String.UnicodeScalarView(sanitized.unicodeScalars.prefix(48)))
        let url = folder.appendingPathComponent("\(basename.isEmpty ? "对话" : basename)_\(date.string(from: .now)).md")
        let subject = title.split(whereSeparator: \.isNewline).joined(separator: " ")
        let entries = messages.filter { !$0.content.isEmpty }.map { message in
            let part = "## \(message.role == .user ? "你" : "助手")\n\n\(message.content)"
            let references = (message.details.sources ?? [])
                .filter { $0.isWebLink && !message.content.contains($0.url.absoluteString) }
                .map { "- <\($0.url.absoluteString)>" }
            return references.isEmpty ? part : part + "\n\n### 来源\n\n" + references.joined(separator: "\n")
        }
        let markdown = (["# \(subject)"] + entries).joined(separator: "\n\n") + "\n"
        try Data(markdown.utf8).write(to: url, options: .atomic)

        let contents = try? manager.contentsOfDirectory(at: exports, includingPropertiesForKeys: [.creationDateKey])
        for item in contents ?? [] {
            if let created = try? item.resourceValues(forKeys: [.creationDateKey]).creationDate,
               created < Date.now.addingTimeInterval(-86400) {
                try? manager.removeItem(at: item)
            }
        }
        return url
    }
}

enum ClaudeDateParser {
    private static let lock = NSLock()
    nonisolated(unsafe) private static let parseCache: NSCache<NSString, AnyObject> = {
        let cache = NSCache<NSString, AnyObject>()
        cache.countLimit = 1024
        return cache
    }()
    nonisolated(unsafe) private static let fractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let standardFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
    private static let hhmmFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let monthDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        return formatter
    }()

    static func parse(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }
        let key = value as NSString
        if let cached = parseCache.object(forKey: key) {
            return cached as? Date
        }
        lock.lock()
        let parsed = fractionalFormatter.date(from: value) ?? standardFormatter.date(from: value)
        lock.unlock()
        parseCache.setObject((parsed as NSDate?) ?? NSNull(), forKey: key)
        return parsed
    }

    static func formatHHmm(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return hhmmFormatter.string(from: date)
    }

    static func formatMonthDay(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return monthDayFormatter.string(from: date)
    }
}

enum ClaudeThinkingEffort: String, CaseIterable, Identifiable, Sendable {
    case off
    case low
    case high
    case max

    static let storageKey = "claude.chat.thinkingEffort"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "关闭"
        case .low: "低"
        case .high: "高"
        case .max: "最高"
        }
    }

    var isRecommended: Bool { self == .low }
    var isHighCostWarning: Bool { self == .max }

    static func loadSaved() -> ClaudeThinkingEffort {
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let effort = ClaudeThinkingEffort(rawValue: raw) else {
            return .low
        }
        return effort
    }

    func save() {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey)
    }
}

#if DEBUG
enum ClaudeDemoFixtures {
    static let proofSessions: [ClaudeChatSession] = [
        ClaudeChatSession(
            id: "demo-1",
            title: "SwiftUI 推拉抽屉动效调优",
            createdAt: Date().addingTimeInterval(-3600),
            updatedAt: Date().addingTimeInterval(-3600)
        ),
        ClaudeChatSession(
            id: "demo-2",
            title: "DeepSeek SSE 流式解析方案",
            createdAt: Date().addingTimeInterval(-7200),
            updatedAt: Date().addingTimeInterval(-7200)
        ),
        ClaudeChatSession(
            id: "demo-3",
            title: "TokenBoard 网关认证检查",
            createdAt: Date().addingTimeInterval(-86400),
            updatedAt: Date().addingTimeInterval(-86400)
        )
    ]

    static let demoConversationTitle = "SwiftUI 流式 SSE 解析"

    static let demoMessages: [ClaudeChatMessage] = [
        ClaudeChatMessage(
            id: "demo-m0-user",
            role: .user,
            content: "接上次的讨论，能先说说服务端怎样标记一条消息的边界吗？"
        ),
        ClaudeChatMessage(
            id: "demo-m0-assistant",
            role: .assistant,
            content: """
            服务端会将每条事件写成一组文本行，并用一个空行结束整组事件。

            读取时可以先按行累积，再解析完整的事件。下面用 Swift 来看一个例子。
            """
        ),
        ClaudeChatMessage(
            id: "demo-m1",
            role: .user,
            content: "用 Swift `URLSession.shared.bytes(for:)` 逐行解析 SSE 流时，怎样确保中文 token 和 `[DONE]` 边界安全？"
        ),
        ClaudeChatMessage(
            id: "demo-m2",
            role: .assistant,
            content: """
            使用 `bytes.lines` 是最简洁的原生方案，它内部会按 UTF-8 解码并保留完整的行边界，需要注意三点：

            ### 1. 过滤非数据行与 `[DONE]` 终止符
            - 仅处理以 `data:` 开头的行，去除前缀与首尾空白。
            - 遇到 `[DONE]` 时立即结束循环，不要尝试 JSON 解码。

            ### 2. 示例实现

            ```swift
            for try await rawLine in bytes.lines {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard line.hasPrefix("data:") else { continue }
                let payload = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                if payload == "[DONE]" { break }
                let event = try JSONDecoder().decode(SSEEvent.self, from: Data(payload.utf8))
                continuation.yield(event)
            }
            ```

            这样既能实时吐出增量文字，也能在取消 `Task` 时自动中断底层网络流。
            """,
            thinking: "用户询问 URLSession AsyncBytes 解析 SSE 时的 UTF-8 与 [DONE] 边界处理，给出简洁可执行的 Swift 并发代码。",
            details: ClaudeChatDetails(
                thinkingSeconds: 4,
                contextTokens: 309_000,
                contextWindow: 1_000_000
            )
        )
    ]
}
#endif

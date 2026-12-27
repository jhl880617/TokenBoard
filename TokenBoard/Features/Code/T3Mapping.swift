import Foundation
import CryptoKit

struct T3UsagePricingInfo: Codable, Sendable, Equatable {
    let status: String?
    let source: String?
    let fetchedAt: String?
    let knownModels: Int?
}

struct T3UnpricedModel: Codable, Sendable, Identifiable, Equatable {
    let model: String
    let provider: String?
    let tokenCount: Int
    let requestCount: Int

    var id: String { model }
}

struct T3UsagePriceOverride: Codable, Sendable, Equatable {
    var input: Double
    var output: Double
    var cacheRead: Double?
    var cacheWrite: Double?

    init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    init?(_ json: CodeJSONValue) {
        guard let input = json.field("inputCostPerMillionTokens")?.numberValue,
              let output = json.field("outputCostPerMillionTokens")?.numberValue,
              input.isFinite, output.isFinite, input >= 0, output >= 0 else { return nil }
        let cacheRead = json.field("cacheReadCostPerMillionTokens")?.numberValue
        let cacheWrite = json.field("cacheWriteCostPerMillionTokens")?.numberValue
        if let cacheRead, !(cacheRead.isFinite && cacheRead >= 0) { return nil }
        if let cacheWrite, !(cacheWrite.isFinite && cacheWrite >= 0) { return nil }
        self.init(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
    }

    var jsonValue: CodeJSONValue {
        var fields: [String: CodeJSONValue] = [
            "inputCostPerMillionTokens": .double(input),
            "outputCostPerMillionTokens": .double(output)
        ]
        if let cacheRead { fields["cacheReadCostPerMillionTokens"] = .double(cacheRead) }
        if let cacheWrite { fields["cacheWriteCostPerMillionTokens"] = .double(cacheWrite) }
        return .object(fields)
    }
}

struct T3UsagePricingSettings: Sendable, Equatable {
    var overrides: [String: T3UsagePriceOverride]
    var aliases: [String: String]
    var canEdit: Bool

    init(overrides: [String: T3UsagePriceOverride] = [:], aliases: [String: String] = [:], canEdit: Bool) {
        self.overrides = overrides
        self.aliases = aliases
        self.canEdit = canEdit
    }

    init(config: CodeJSONValue?, canEdit: Bool) {
        let settings = config.flatMap(T3Mapping.settings)
        var parsedOverrides: [String: T3UsagePriceOverride] = [:]
        for (model, value) in settings?.t3Object("usagePriceOverrides") ?? [:] {
            guard let override = T3UsagePriceOverride(value) else { continue }
            parsedOverrides[model] = override
        }
        var parsedAliases: [String: String] = [:]
        for (model, value) in settings?.t3Object("usageModelAliases") ?? [:] {
            if let target = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
                parsedAliases[model] = target
            }
        }
        self.init(overrides: parsedOverrides, aliases: parsedAliases, canEdit: canEdit)
    }

    var customModels: [String] {
        Array(Set(overrides.keys).union(aliases.keys)).sorted()
    }
}

/// An index is built once for each shell/config revision and reused by both shell reads.
struct T3ShellPresentation {
    let status: CodeHostStatus
    let list: CodeSessionsListResponse
    let byID: [String: CodeSessionSummary]
    let activeIDs: Set<String>
}

struct T3ShellPresentationCache {
    private var entry: (label: String, value: T3ShellPresentation)?
    private var previousByID: [String: CodeSessionSummary]?
    private var lastInput: (shell: CodeJSONValue, config: CodeJSONValue?, primed: Bool)?
    private var rows: T3ShellRowCache? = T3ShellRowCache()
    #if TOKENBOARD_SNAPSHOT_CHECKS
    private var coldMappings = 0
    #endif

    /// On invalidation keep only the old lookup table (copy-on-write), not the
    /// status or sorted lists. The row memo never stores a second full summary.
    mutating func invalidate() {
        if lastInput != nil, let entry { previousByID = entry.value.byID }
        entry = nil
    }

    /// Cached requirements, titles and snippets never cross a transport/pairing boundary.
    mutating func reset() {
        entry = nil
        previousByID = nil
        lastInput = nil
        rows = T3ShellRowCache()
        #if TOKENBOARD_SNAPSHOT_CHECKS
        coldMappings = 0
        #endif
    }

    mutating func read(label: String, config: CodeJSONValue?, shell: () -> CodeJSONValue) -> T3ShellPresentation {
        if let entry, entry.label == label { return entry.value }
        let input = shell()
        let count = input.t3Array("threads").count + input.t3Array("archivedThreads").count
        let previous = previousByID ?? entry?.value.byID
        let value: T3ShellPresentation
        let eligible = count > 0 && count <= T3ShellRowCache.maximumRows
        if eligible, let previous, let lastInput,
           Self.likelySparse(previous: lastInput.shell, next: input) {
            if !lastInput.primed {
                // The initial projection only takes a reference to the source.
                // Build the memo at the first incremental read, not on startup.
                T3Mapping.primeShellRowCache(shell: lastInput.shell, config: lastInput.config, previous: previous, cache: &rows)
            }
            value = T3Mapping.shellPresentation(
                shell: input, config: config, label: label, previous: previous, rowCache: &rows
            )
            self.lastInput = (input, config, true)
        } else {
            value = T3Mapping.shellPresentation(shell: input, config: config, label: label)
            rows?.removeAll()
            lastInput = eligible ? (input, config, false) : nil
            #if TOKENBOARD_SNAPSHOT_CHECKS
            if eligible { coldMappings += count }
            #endif
        }
        previousByID = nil
        entry = (label, value)
        return value
    }

    /// A few raw slots can decide which implementation to use, never what the
    /// user sees. Heavy replacement/reordering is cheaper through the original
    /// complete mapper; real cache hits below still require exact input equality.
    private static func likelySparse(previous: CodeJSONValue, next: CodeJSONValue) -> Bool {
        var estimate = 0
        var total = 0
        for key in ["threads", "archivedThreads"] {
            let before = previous.t3Array(key)
            let after = next.t3Array(key)
            let count = max(before.count, after.count)
            guard count > 0 else { continue }
            total += count
            let samples = min(count, 17)
            var matching = 0
            for step in 0..<samples {
                let index = step * count / samples
                guard index < after.count else { continue }
                let nextRow = after[index]
                if index < before.count, before[index] == nextRow {
                    matching += 1
                    continue
                }
                // A single insertion or move shifts stable neighbors by a slot.
                // Probe nearby ids before calling it a large replacement.
                let lower = max(0, index - 2), upper = min(before.count, index + 3)
                if lower < upper, let id = nextRow.t3String("id"),
                   (lower..<upper).contains(where: {
                       $0 != index && before[$0].t3String("id") == id && before[$0] == nextRow
                   }) {
                    matching += 1
                }
            }
            estimate += count * matching / samples
        }
        return total < 64 || estimate * 2 >= total
    }

    #if TOKENBOARD_SNAPSHOT_CHECKS
    var rowMappingCount: Int { coldMappings + (rows?.mappingCount ?? 0) }
    var cachedRowCount: Int { rows?.count ?? 0 }
    #endif
}

/// Each summary can be recovered from the last presentation when its source
/// and current metadata match. Duplicate IDs never share that lookup.
fileprivate struct T3ShellRowCache {
    static let maximumRows = 8_192

    struct Key: Hashable {
        let id: String
        let archived: Bool
    }

    private struct Entry {
        let source: CodeJSONValue
        let project: CodeJSONValue?
        let label: String?
        let driver: String?
        let visible: Bool
    }

    private var entries: [Key: Entry] = [:]
    private var duplicateIDs: Set<String> = []

    #if TOKENBOARD_SNAPSHOT_CHECKS
    private(set) var mappingCount = 0
    var count: Int { entries.count }
    #endif

    mutating func read(
        _ key: Key, row: CodeJSONValue, project: CodeJSONValue?, label: String?, driver: String?,
        previous: CodeSessionSummary?, duplicateInThisFrame: Bool, build: () -> CodeSessionSummary?
    ) -> CodeSessionSummary? {
        if !duplicateInThisFrame, !duplicateIDs.contains(key.id),
           let entry = entries[key], entry.source == row, entry.project == project,
           entry.label == label, entry.driver == driver {
            if !entry.visible { return nil }
            if var previous {
                // A parent in byID carries counts derived from *old* children.
                // Restore its mapper defaults before deriving today's counts.
                if previous.subagentCount != nil {
                    previous.subagentCount = nil
                    previous.runningSubagentCount = row.t3Int("runningSubagentCount").flatMap { $0 > 0 ? $0 : nil }
                }
                return previous
            }
        }
        let summary = build()
        entries[key] = Entry(source: row, project: project, label: label, driver: driver, visible: summary != nil)
        #if TOKENBOARD_SNAPSHOT_CHECKS
        mappingCount += 1
        #endif
        return summary
    }

    mutating func seed(_ key: Key, row: CodeJSONValue, project: CodeJSONValue?, label: String?, driver: String?,
                       visible: Bool) {
        if entries[key] != nil || entries[.init(id: key.id, archived: !key.archived)] != nil {
            duplicateIDs.insert(key.id)
        }
        entries[key] = Entry(source: row, project: project, label: label, driver: driver, visible: visible)
    }

    mutating func finish(retaining keys: Set<Key>, duplicates: Set<String>) {
        duplicateIDs = duplicates
        // Every kept key has already been looked up or inserted in this read.
        guard keys.count != entries.count else { return }
        entries = entries.filter { keys.contains($0.key) }
    }

    mutating func removeAll() {
        entries.removeAll()
        duplicateIDs.removeAll()
    }
}

/// 把 T3 的线程 / 条目 / 请求 / 配置翻译成现有界面结构，纯函数，不持有状态。
enum T3Mapping {
    // Memory only: a cached shell may never survive changing the paired credential.
    static func shellCredentialIdentity(_ token: String) -> Data {
        Data(SHA256.hash(data: Data(token.utf8)))
    }

    struct TimelineEntry {
        let item: CodeTimelineItem
        let ordinal: Int
    }

    struct ApprovalContext {
        let request: CodeApprovalRequest
        let kind: String
        let decisions: [String: String]
        let questionId: String?
        let answerValues: [String: String]
        let supportsFeedback: Bool
    }

    // T3 增量包含完整实例顺序，仅省略三个未变化的数组。先展开本批次的能力引用。
    static func configuration(_ incoming: CodeJSONValue, previous: CodeJSONValue? = nil,
                              delta: Bool = false) -> CodeJSONValue {
        var result = previous?.objectValue ?? [:]
        for (key, value) in incoming.objectValue ?? [:] { result[key] = value }
        if let settings = incoming.field("settings") ?? incoming.field("sparseSettings") {
            result["settings"] = settings
            result.removeValue(forKey: "sparseSettings")
        }
        guard let providers = incoming.field("providers")?.arrayValue else { return .object(result) }
        let profiles = incoming.t3Object("modelCapabilityProfiles")
        let prior = previous?.t3Array("providers") ?? []
        result["providers"] = .array(providers.map { row in
            var provider = row.objectValue ?? [:]
            if let models = row.field("models")?.arrayValue, !profiles.isEmpty {
                provider["models"] = .array(models.map { model in
                    var caps = model.t3Object("capabilities")
                    guard let id = caps["optionProfileId"]?.stringValue, let options = profiles[id],
                          var fields = model.objectValue else { return model }
                    caps["optionDescriptors"] = options
                    fields["capabilities"] = .object(caps)
                    return .object(fields)
                })
            }
            if delta, let id = row.t3String("instanceId"),
               let old = prior.first(where: { $0.t3String("instanceId") == id }) {
                for key in ["models", "slashCommands", "skills"] where provider[key] == nil {
                    provider[key] = old.field(key)
                }
            }
            return .object(provider)
        })
        return .object(result)
    }


    // MARK: - 时间

    static func date(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        return ClaudeDateParser.parse(raw)
    }

    static func durationMs(start: String?, end: String?) -> Double? {
        guard let start = date(start), let end = date(end) else { return nil }
        let ms = end.timeIntervalSince(start) * 1000
        return ms >= 0 ? ms : nil
    }

    // MARK: - 基础翻译

    static func sourceLabel(_ creationSource: String?) -> String {
        switch creationSource {
        case "mobile": return "ios"
        case "web": return "desktop"
        default: return "t3"
        }
    }

    static func canonicalThinkingLevel(_ raw: String?) -> String? {
        T3ModelWire.canonicalReasoning(raw)
    }

    private static let automationPrefixRegex = try? NSRegularExpression(
        pattern: #"^\[Triggered by schedule task:\s*([^\r\n\]]+)\]\r?\n\r?\n"#
    )
    private static let automationIdRegex = try? NSRegularExpression(
        pattern: #"^scheduled-task-message:(.+):\d+:(?:scheduled|manual)$"#
    )

    private static func parseAutomationUserMessage(
        id: String,
        text: String,
        scheduledTaskId: String?,
        createdBy: String?
    ) -> (text: String, isAutomation: Bool, scheduledTaskId: String?, title: String?) {
        var cleanText = text
        var capturedTitle: String? = nil
        var matchedPrefix = false

        if let regex = automationPrefixRegex {
            let nsText = text as NSString
            let range = NSRange(location: 0, length: nsText.length)
            if let match = regex.firstMatch(in: text, range: range) {
                matchedPrefix = true
                if match.numberOfRanges > 1 {
                    let titleRange = match.range(at: 1)
                    if titleRange.location != NSNotFound {
                        let rawTitle = nsText.substring(with: titleRange)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !rawTitle.isEmpty { capturedTitle = rawTitle }
                    }
                }
                cleanText = nsText.substring(from: match.range.upperBound)
            }
        }

        var idTaskId: String? = nil
        if let regex = automationIdRegex {
            let nsId = id as NSString
            let range = NSRange(location: 0, length: nsId.length)
            if let match = regex.firstMatch(in: id, range: range), match.numberOfRanges > 1 {
                let taskRange = match.range(at: 1)
                if taskRange.location != NSNotFound {
                    let candidate = nsId.substring(with: taskRange)
                    if !candidate.isEmpty { idTaskId = candidate }
                }
            }
        }

        let explicitTaskId = scheduledTaskId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyExplicitTaskId = (explicitTaskId?.isEmpty == false) ? explicitTaskId : nil
        let isAutomation = nonEmptyExplicitTaskId != nil
            || matchedPrefix
            || idTaskId != nil
        return (
            text: isAutomation ? cleanText : text,
            isAutomation: isAutomation,
            scheduledTaskId: nonEmptyExplicitTaskId ?? idTaskId,
            title: capturedTitle
        )
    }

    /// 对齐 T3 `resolveUserMessagePresentation`：识别由其他会话 Agent 发送的跨对话提示词，默认折叠成单行胶囊。
    private static func parseCrossThreadAgentMeta(
        _ value: CodeJSONValue,
        isAutomation: Bool
    ) -> (isAgent: Bool, senderThreadId: String?, senderThreadTitle: String?) {
        guard !isAutomation else { return (false, nil, nil) }
        let createdBy = value.t3String("createdBy")
        let creationSource = value.t3String("creationSource")
        let linked = value.field("linkedSender")
        let rawSenderThreadId = value.t3String("senderThreadId") ?? linked?.t3String("threadId")
        let senderThreadId = rawSenderThreadId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptySenderId = (senderThreadId?.isEmpty == false) ? senderThreadId : nil
        let rawTitle = linked?.t3String("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let senderTitle = (rawTitle?.isEmpty == false) ? rawTitle : nil
        let isAgent = (createdBy == "agent" && creationSource != "server") || nonEmptySenderId != nil
        return (isAgent, nonEmptySenderId, senderTitle)
    }

    static func messageEntry(_ message: CodeJSONValue, engine: String) -> TimelineEntry? {
        guard let id = message.t3String("id"), let role = message.t3String("role") else { return nil }
        guard role == "user" || role == "assistant" else { return nil }
        let attachments = message.t3Array("attachments").compactMap(attachment)
        let rawText = message.t3String("text") ?? ""
        let parsed = role == "user"
            ? parseAutomationUserMessage(
                id: id,
                text: CodeFileQuote.displayText(rawText, context: message.field("context")),
                scheduledTaskId: message.t3String("scheduledTaskId"),
                createdBy: message.t3String("createdBy")
            )
            : (text: rawText, isAutomation: false, scheduledTaskId: nil, title: nil)
        let source: String = if role == "user" {
            parsed.isAutomation ? "automation" : sourceLabel(message.t3String("creationSource"))
        } else {
            engine
        }
        let agentMeta = role == "user"
            ? parseCrossThreadAgentMeta(message, isAutomation: parsed.isAutomation)
            : (isAgent: false, senderThreadId: nil, senderThreadTitle: nil)
        let contextRecords = CodeContextRecord.extract(from: message.field("context"))
        return TimelineEntry(
            item: CodeTimelineItem(
                id: id,
                role: role,
                text: parsed.text,
                thinking: "",
                model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: source,
                timestamp: message.t3String("createdAt") ?? message.t3String("updatedAt") ?? "",
                toolCall: nil,
                attachments: attachments.isEmpty ? nil : attachments,
                runId: message.t3String("runId"),
                scheduledTaskId: parsed.scheduledTaskId,
                automationTitle: parsed.title,
                isAutomation: parsed.isAutomation ? true : nil,
                isAgentMessage: agentMeta.isAgent ? true : nil,
                senderThreadId: agentMeta.senderThreadId,
                senderThreadTitle: agentMeta.senderThreadTitle,
                ordinal: message.t3Int("ordinal"),
                originMessageID: role == "user" ? id : nil,
                contextRecords: contextRecords.isEmpty ? nil : contextRecords
            ),
            ordinal: message.t3Int("ordinal") ?? Int.max
        )
    }

    static func toolKind(name: String) -> String {
        let lower = name.lowercased()
        if lower.hasPrefix("mcp__") || lower.contains("mcp") { return "mcp" }
        if lower.contains("read") || lower.contains("view") || lower.contains("cat") { return "read" }
        if lower.contains("write") || lower.contains("create") { return "write" }
        if lower.contains("edit") || lower.contains("replace") || lower.contains("patch") || lower.contains("apply") {
            return "edit"
        }
        if lower.contains("bash") || lower.contains("shell") || lower.contains("exec")
            || lower.contains("command") || lower.contains("terminal") {
            return "bash"
        }
        if lower.contains("search") || lower.contains("grep") || lower.contains("glob") || lower.contains("find") {
            return "search"
        }
        return "tool"
    }

    static func toolStatus(_ status: String) -> String {
        switch status {
        case "running", "pending", "waiting": return "running"
        case "failed": return "error"
        default: return "done"
        }
    }

    static func attachment(_ value: CodeJSONValue) -> CodeTimelineAttachment? {
        guard let name = value.t3String("name") else { return nil }
        let type = value.t3String("type") ?? "file"
        return CodeTimelineAttachment(
            kind: type == "image" ? "image" : "file",
            name: name,
            mimeType: value.t3String("mimeType") ?? "application/octet-stream",
            id: value.t3String("id"),
            sizeBytes: value.t3Int("sizeBytes")
        )
    }

    private static func jsonText(_ value: CodeJSONValue?, limit: Int = 4000) -> String {
        guard let value, !value.isNull else { return "" }
        if let text = value.stringValue { return String(text.prefix(limit)) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return value.displayText
        }
        return String(text.prefix(limit))
    }

    private static func firstLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces) ?? text
    }

    private static func toolSummary(name: String, title: String?, input: CodeJSONValue?) -> String {
        if let input, case .object(let object) = input {
            for key in ["path", "file_path", "filePath", "target", "command", "cmd", "query", "pattern", "prompt"] {
                if let value = object[key]?.stringValue, !value.isEmpty { return firstLine(value) }
            }
        }
        if let input, let text = input.stringValue, !text.isEmpty { return firstLine(text) }
        if let title, !title.isEmpty, title != name { return firstLine(title) }
        return name
    }

    // MARK: - 时间线条目

    static func timelineEntry(
        _ item: CodeJSONValue,
        model: String?,
        engine: String,
        plans: [String: CodeJSONValue] = [:]
    ) -> TimelineEntry? {
        guard let id = item.t3String("id"), let type = item.t3String("type") else { return nil }
        let ordinal = item.t3Int("ordinal") ?? Int.max
        let status = item.t3String("status") ?? "completed"
        let startedAt = item.t3String("startedAt")
        let completedAt = item.t3String("completedAt")
        let timestamp = startedAt ?? completedAt ?? item.t3String("updatedAt") ?? ""
        let duration = durationMs(start: startedAt, end: completedAt)
        let title = item.t3String("title")

        func make(
            role: String,
            text: String = "",
            thinking: String = "",
            toolCall: CodeToolCall? = nil,
            attachments: [CodeTimelineAttachment]? = nil,
            htmlRender: CodeHTMLRender? = nil,
            source: String? = nil,
            model modelValue: String? = nil,
            durationMs durationValue: Double? = nil,
            itemKind: String? = nil,
            phase: String? = nil,
            delivery: String? = nil,
            scheduledTaskId: String? = nil,
            automationTitle: String? = nil,
            isAutomation: Bool? = nil,
            isAgentMessage: Bool? = nil,
            senderThreadId: String? = nil,
            senderThreadTitle: String? = nil,
            isContentOmitted: Bool = false,
            viewedImages: [CodeToolOutputImage]? = nil,
            mcpApp: CodeMcpAppRender? = nil,
            homeWidget: CodeHomeWidgetRef? = nil,
            todoSteps: [CodeTodoStep]? = nil,
            secretRequest: CodeSecretRequestInfo? = nil,
            feedbackRequest: CodeFeedbackRequestInfo? = nil,
            linkRequest: CodeLinkRequestInfo? = nil,
            handoffRequest: CodeHandoffRequestInfo? = nil,
            threadEvent: CodeThreadEventInfo? = nil,
            errorDetail: CodeErrorDetail? = nil,
            mcpSignIn: CodeMcpSignInNotice? = nil,
            compactionSummary: String? = nil,
            contextRecords: [CodeContextRecord]? = nil
        ) -> TimelineEntry {
            TimelineEntry(
                item: CodeTimelineItem(
                    id: id,
                    role: role,
                    text: text,
                    thinking: thinking,
                    model: modelValue,
                    durationMs: durationValue,
                    tokensBefore: nil,
                    sourceClient: source ?? engine,
                    timestamp: timestamp,
                    toolCall: toolCall,
                    attachments: attachments,
                    htmlRender: htmlRender,
                    runId: item.t3String("runId"),
                    itemKind: itemKind,
                    phase: phase,
                    delivery: delivery,
                    scheduledTaskId: scheduledTaskId,
                    automationTitle: automationTitle,
                    isAutomation: isAutomation,
                    isAgentMessage: isAgentMessage,
                    senderThreadId: senderThreadId,
                    senderThreadTitle: senderThreadTitle,
                    ordinal: item.t3Int("ordinal"),
                    originMessageID: role == "user" ? item.t3String("messageId") : nil,
                    isContentOmitted: isContentOmitted,
                    viewedImages: viewedImages,
                    mcpApp: mcpApp,
                    homeWidget: homeWidget,
                    todoSteps: todoSteps,
                    secretRequest: secretRequest,
                    feedbackRequest: feedbackRequest,
                    linkRequest: linkRequest,
                    handoffRequest: handoffRequest,
                    threadEvent: threadEvent,
                    errorDetail: errorDetail,
                    mcpSignIn: mcpSignIn,
                    compactionSummary: compactionSummary,
                    contextRecords: contextRecords
                ),
                ordinal: ordinal
            )
        }

        func tool(
            name: String,
            kind: String,
            summary: String,
            arguments: [String: CodeJSONValue]?,
            output: String,
            isError: Bool,
            diff: CodeToolDiff? = nil,
            isContentOmitted: Bool = false,
            outputImages: [CodeToolOutputImage]? = nil,
            viewedImages: [CodeToolOutputImage]? = nil,
            childThreadId: String? = nil,
            childThreadTitle: String? = nil,
            threadEvent: CodeThreadEventInfo? = nil
        ) -> TimelineEntry {
            make(
                role: "tool",
                toolCall: CodeToolCall(
                    id: id,
                    name: name,
                    kind: kind,
                    summary: summary,
                    arguments: arguments,
                    output: output,
                    isError: isError,
                    status: toolStatus(status),
                    durationMs: duration,
                    diff: diff,
                    isContentOmitted: isContentOmitted,
                    outputImages: outputImages,
                    childThreadId: childThreadId,
                    childThreadTitle: childThreadTitle
                ),
                isContentOmitted: isContentOmitted,
                viewedImages: viewedImages,
                threadEvent: threadEvent
            )
        }

        switch type {
        case "user_message":
            let attachments = item.t3Array("attachments").compactMap(attachment)
            let contextRecords = CodeContextRecord.extract(from: item.field("context"))
            let parsed = parseAutomationUserMessage(
                id: id,
                text: CodeFileQuote.displayText(item.t3String("text") ?? "", context: item.field("context")),
                scheduledTaskId: item.t3String("scheduledTaskId"),
                createdBy: item.t3String("createdBy")
            )
            let agentMeta = parseCrossThreadAgentMeta(item, isAutomation: parsed.isAutomation)
            return make(
                role: "user",
                text: parsed.text,
                attachments: attachments.isEmpty ? nil : attachments,
                source: parsed.isAutomation ? "automation" : sourceLabel(item.t3String("creationSource")),
                scheduledTaskId: parsed.scheduledTaskId,
                automationTitle: parsed.title,
                isAutomation: parsed.isAutomation ? true : nil,
                isAgentMessage: agentMeta.isAgent ? true : nil,
                senderThreadId: agentMeta.senderThreadId,
                senderThreadTitle: agentMeta.senderThreadTitle,
                contextRecords: contextRecords.isEmpty ? nil : contextRecords
            )

        case "assistant_message":
            let attachments = item.t3Array("attachments").compactMap(attachment)
            let contextRecords = CodeContextRecord.extract(from: item.field("context"))
            var text = item.t3String("text") ?? ""
            let omitted = text.isEmpty && item.t3Bool("textOmitted") == true
            if omitted { text = "（内容已省略）" }
            let streaming = item.t3Bool("streaming") ?? false
            if text.isEmpty, attachments.isEmpty, status == "completed", !streaming { return nil }
            return make(
                role: "assistant",
                text: text,
                attachments: attachments.isEmpty ? nil : attachments,
                model: model,
                durationMs: duration,
                itemKind: "assistant_message",
                phase: item.t3String("phase"),
                delivery: item.t3String("delivery"),
                isContentOmitted: omitted,
                contextRecords: contextRecords.isEmpty ? nil : contextRecords
            )

        case "reasoning":
            var text = item.t3String("text") ?? ""
            let omitted = text.isEmpty && item.t3Bool("textOmitted") == true
            if omitted { text = "（思考过程已省略，展开后自动加载）" }
            guard !text.isEmpty else { return nil }
            return make(
                role: "assistant",
                thinking: text,
                model: model,
                durationMs: duration,
                itemKind: "reasoning",
                isContentOmitted: omitted
            )

        case "proposed_plan":
            let markdown = item.t3String("markdown") ?? ""
            guard !markdown.isEmpty else { return nil }
            let planId = item.t3String("planId")
            let planStatus = planId.flatMap { plans[$0]?.t3String("status") }
                ?? (item.t3Bool("streaming") == true ? "streaming" : "proposed")
            return make(
                role: "assistant",
                text: markdown,
                model: model,
                durationMs: duration,
                itemKind: "proposed_plan",
                threadEvent: CodeThreadEventInfo(
                    eventKind: "proposed_plan",
                    title: title ?? "实现计划",
                    planId: planId,
                    planStatus: planStatus
                )
            )

        case "todo_list":
            let rawSteps = item.t3Array("steps")
            let parsedSteps: [CodeTodoStep] = rawSteps.enumerated().compactMap { idx, step in
                guard let text = step.t3String("text"), !text.isEmpty else { return nil }
                let stepId = step.t3String("id") ?? "\(id)-step-\(idx)"
                let stepStatus = step.t3String("status") ?? "pending"
                return CodeTodoStep(id: stepId, text: text, status: stepStatus)
            }
            let steps = parsedSteps.map { step -> String in
                let mark: String
                switch step.status {
                case "completed": mark = "x"
                case "running", "in_progress": mark = "~"
                default: mark = " "
                }
                return "- [\(mark)] \(step.text)"
            }
            var text = steps.joined(separator: "\n")
            if let explanation = item.t3String("explanation"), !explanation.isEmpty {
                text = explanation + (text.isEmpty ? "" : "\n\n" + text)
            }
            guard !text.isEmpty else { return nil }
            return make(
                role: "assistant",
                thinking: text,
                model: model,
                durationMs: duration,
                itemKind: "todo_list",
                todoSteps: parsedSteps.isEmpty ? nil : parsedSteps
            )

        case "command_execution":
            let command = item.t3String("input") ?? ""
            let failed = status == "failed"
                || (item.t3Int("exitCode").map { $0 != 0 } ?? false)
                || (item.t3Bool("outputIndicatesFailure") ?? false)
            var output = item.t3String("output") ?? ""
            let omitted = output.isEmpty && item.t3Bool("outputOmitted") == true
            if omitted { output = "（输出已省略，展开后自动加载）" }
            return tool(
                name: title ?? "bash",
                kind: "bash",
                summary: firstLine(command),
                arguments: command.isEmpty ? nil : ["command": .string(command)],
                output: output,
                isError: failed,
                isContentOmitted: omitted
            )

        case "file_change":
            let rawFileName = item.t3String("fileName") ?? ""
            let changePaths = item.t3Array("changes").compactMap { $0.t3String("path") }.filter { !$0.isEmpty }
            let fileName = rawFileName.isEmpty ? (changePaths.first ?? "") : rawFileName
            let summary: String
            if changePaths.count > 1 {
                summary = "\(fileName) 等 \(changePaths.count) 个文件"
            } else {
                summary = fileName
            }
            let diffText = item.t3String("diffStr") ?? ""
            let additions = item.t3Int("additions") ?? 0
            let deletions = item.t3Int("deletions") ?? 0
            let diffOmitted = diffText.isEmpty && (item.t3Bool("diffOmitted") == true || item.t3Bool("outputOmitted") == true)
            let diff = diffText.isEmpty
                ? nil
                : CodeToolDiff(path: fileName, added: additions, removed: deletions, text: diffText, truncated: false)
            return tool(
                name: title ?? "edit",
                kind: title == "write" ? "write" : "edit",
                summary: summary,
                arguments: fileName.isEmpty ? nil : ["path": .string(fileName)],
                output: diffOmitted ? "（改动详情已省略，展开后自动加载）" : "",
                isError: status == "failed",
                diff: diff,
                isContentOmitted: diffOmitted
            )

        case "file_search":
            return tool(
                name: title ?? "search",
                kind: "search",
                summary: item.t3String("pattern") ?? "",
                arguments: nil,
                output: formatFileSearchResults(item.field("results")),
                isError: status == "failed"
            )

        case "web_search":
            let patterns = item.t3Array("patterns").compactMap(\.stringValue).joined(separator: " ")
            return tool(
                name: title ?? "web_search",
                kind: "search",
                summary: patterns,
                arguments: nil,
                output: formatWebSearchResults(item.field("results")),
                isError: status == "failed"
            )

        case "dynamic_tool":
            let name = item.t3String("toolName") ?? title ?? "tool"
            let input = item.field("input")
            let outputVal = item.field("output")
            if status == "completed" {
                if let htmlRender = extractHTMLRender(toolName: name, output: outputVal, input: input) {
                    return make(
                        role: "assistant",
                        htmlRender: htmlRender,
                        model: model,
                        durationMs: duration,
                        itemKind: "html_render"
                    )
                }
                if let sentMessage = extractSentMessage(output: outputVal) {
                    return make(
                        role: "assistant",
                        text: sentMessage,
                        model: model,
                        durationMs: duration,
                        itemKind: "sent_message"
                    )
                }
                if let mcpApp = extractMcpApp(toolName: name, output: outputVal, input: input) {
                    return make(
                        role: "assistant",
                        model: model,
                        durationMs: duration,
                        itemKind: "mcp_app",
                        mcpApp: mcpApp
                    )
                }
                if let homeWidget = extractHomeWidget(output: outputVal, input: input) {
                    return make(
                        role: "assistant",
                        model: model,
                        durationMs: duration,
                        itemKind: "home_widget",
                        homeWidget: homeWidget
                    )
                }
                if let recordingAttachment = extractPreviewRecording(toolName: name, output: outputVal) {
                    return make(
                        role: "assistant",
                        attachments: [recordingAttachment],
                        model: model,
                        durationMs: duration,
                        itemKind: "preview_recording"
                    )
                }
            }
            let viewedImages = extractViewedImages(item: item, id: id)
            let outputImages = extractToolOutputImages(output: outputVal, id: id)
            let delegateThread = extractDelegatedThread(output: outputVal, input: input)
            let omitted = item.t3Bool("outputOmitted") == true && (outputVal == nil || outputVal?.isNull == true)
            let arguments: [String: CodeJSONValue]?
            if let input, case .object(let object) = input {
                arguments = object
            } else if let input, !input.isNull {
                arguments = ["input": input]
            } else {
                arguments = nil
            }
            // 只读跨会话查询（如 t3_thread_read / t3_thread_list）属于内部思考步骤，折叠进工作过程，不外露到主对话流。
            let lowerName = name.lowercased()
            let isPassiveThreadLookup = lowerName.contains("thread_read")
                || lowerName.contains("thread_list")
                || lowerName.contains("thread_search")
            let delegateEvent: CodeThreadEventInfo? = isPassiveThreadLookup ? nil : delegateThread.map {
                CodeThreadEventInfo(
                    eventKind: "subagent",
                    title: $0.title ?? title ?? name,
                    summary: toolSummary(name: name, title: title, input: input),
                    outcome: status,
                    targetThreadId: $0.threadId
                )
            }
            return tool(
                name: name,
                kind: toolKind(name: name),
                summary: toolSummary(name: name, title: title, input: input),
                arguments: arguments,
                output: omitted ? "（输出已省略，展开后自动加载）" : jsonText(outputVal),
                isError: status == "failed",
                isContentOmitted: omitted,
                outputImages: outputImages.isEmpty ? nil : outputImages,
                viewedImages: viewedImages.isEmpty ? nil : viewedImages,
                childThreadId: delegateThread?.threadId,
                childThreadTitle: delegateThread?.title,
                threadEvent: delegateEvent
            )

        case "subagent":
            let name = title ?? "subagent"
            let childThreadId = item.t3String("childThreadId") ?? item.field("remoteChild")?.t3String("threadId")
            let resultOmitted = item.t3Bool("resultOmitted") == true
            let promptOmitted = item.t3Bool("promptOmitted") == true
            var output = item.t3String("result") ?? ""
            if output.isEmpty, let progress = item.t3String("progress"), !progress.isEmpty {
                output = progress
            } else if output.isEmpty, resultOmitted {
                output = "（结果已省略，展开后自动加载）"
            }
            var promptSummary = firstLine(item.t3String("prompt") ?? "")
            if promptSummary.isEmpty, promptOmitted {
                promptSummary = "（提示词已省略）"
            }
            let subagentEvent: CodeThreadEventInfo? = childThreadId != nil
                ? CodeThreadEventInfo(
                    eventKind: "subagent",
                    title: name,
                    summary: promptSummary.isEmpty ? nil : promptSummary,
                    detail: output.isEmpty ? nil : output,
                    outcome: status,
                    targetThreadId: childThreadId
                )
                : nil
            return tool(
                name: name,
                kind: "tool",
                summary: promptSummary,
                arguments: nil,
                output: output,
                isError: status == "failed",
                isContentOmitted: (output.isEmpty || output.contains("已省略")) && (resultOmitted || promptOmitted),
                childThreadId: childThreadId,
                childThreadTitle: name,
                threadEvent: subagentEvent
            )

        case "secret_request":
            let fields: [CodeSecretRequestField] = item.t3Array("fields").compactMap { field in
                guard let name = field.t3String("name"), let label = field.t3String("label") else { return nil }
                return CodeSecretRequestField(
                    name: name,
                    label: label,
                    placeholder: field.t3String("placeholder"),
                    isSecret: field.t3Bool("secret") ?? true,
                    isOptional: field.t3Bool("optional") ?? false
                )
            }
            let info = CodeSecretRequestInfo(
                label: item.t3String("label") ?? title ?? "需要凭据",
                reason: item.t3String("reason") ?? "",
                url: item.t3String("url"),
                placeholder: item.t3String("placeholder"),
                delivery: item.t3String("delivery"),
                fields: fields.isEmpty ? nil : fields,
                status: item.t3String("secretStatus") ?? status
            )
            return make(role: "assistant", itemKind: "secret_request", secretRequest: info)

        case "feedback_request":
            let preview = item.field("preview")
            let info = CodeFeedbackRequestInfo(
                kind: preview?.t3String("kind") ?? "feedback",
                subject: preview?.t3String("subject") ?? title ?? "代理反馈报告",
                expected: preview?.t3String("expected") ?? "",
                actual: preview?.t3String("actual") ?? "",
                workaround: preview?.t3String("workaround") ?? "",
                hasConversationTrace: item.field("conversationTrace") != nil && !(item.field("conversationTrace")?.isNull ?? true),
                status: item.t3String("feedbackStatus") ?? status
            )
            return make(role: "assistant", itemKind: "feedback_request", feedbackRequest: info)

        case "link_request":
            let info = CodeLinkRequestInfo(
                url: item.t3String("url"),
                reason: item.t3String("reason") ?? "",
                environmentId: item.t3String("environmentId"),
                label: item.t3String("label"),
                hint: item.t3String("hint"),
                requestedAccess: item.t3String("requestedAccess"),
                status: item.t3String("linkStatus") ?? status,
                linkedLabel: item.t3String("linkedLabel"),
                failure: item.t3String("failure"),
                runId: item.t3String("runId"),
                nodeId: item.t3String("nodeId")
            )
            return make(role: "assistant", itemKind: "link_request", linkRequest: info)

        case "handoff_request":
            let info = CodeHandoffRequestInfo(
                environmentId: item.t3String("environmentId"),
                label: item.t3String("label"),
                projectId: item.t3String("projectId"),
                continuationPrompt: item.t3String("continuationPrompt"),
                status: item.t3String("handoffStatus") ?? status,
                acceptedLabel: item.t3String("acceptedLabel"),
                runId: item.t3String("runId"),
                nodeId: item.t3String("nodeId")
            )
            return make(role: "assistant", itemKind: "handoff_request", handoffRequest: info)

        case "notification":
            let summary = item.t3String("summary") ?? item.t3String("message") ?? ""
            let detail = item.t3String("detail")
            guard !summary.isEmpty || !(detail ?? "").isEmpty else { return nil }
            let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedDetail = (detail ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let outcome = item.t3String("outcome")
            let sourceKind = item.t3String("source")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ?? item.field("source")?.t3String("kind")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // 过滤 T3 内部后台任务续跑唤醒标记（无详情、仅 "Background activity updated"），避免在对话流里占点不开的卡片。
            if trimmedDetail.isEmpty,
               trimmedSummary.caseInsensitiveCompare("Background activity updated") == .orderedSame,
               (outcome == nil || outcome?.lowercased() == "updated"),
               (sourceKind == nil || sourceKind == "background_task") {
                return nil
            }
            let event = CodeThreadEventInfo(
                eventKind: "notification",
                title: title ?? item.t3String("source") ?? "通知",
                summary: summary,
                detail: detail,
                outcome: outcome
            )
            return make(role: "assistant", itemKind: "notification", threadEvent: event)

        case "thread_created":
            guard let targetThreadId = item.t3String("targetThreadId") else { return nil }
            let event = CodeThreadEventInfo(
                eventKind: "thread_created",
                title: title ?? "已创建新会话",
                targetThreadId: targetThreadId,
                targetModel: item.t3String("targetModel")
            )
            return make(role: "assistant", itemKind: "thread_created", threadEvent: event)

        case "fork":
            guard let targetThreadId = item.t3String("targetThreadId") else { return nil }
            let event = CodeThreadEventInfo(
                eventKind: "fork",
                title: title ?? "已从此处分叉会话",
                targetThreadId: targetThreadId
            )
            return make(role: "assistant", itemKind: "fork", threadEvent: event)

        case "handoff":
            let event = CodeThreadEventInfo(
                eventKind: "handoff",
                title: title ?? "上下文已移交",
                summary: item.t3String("summary"),
                targetModel: item.t3String("toModel"),
                strategy: item.t3String("strategy")
            )
            return make(role: "assistant", itemKind: "handoff", threadEvent: event)

        case "checkpoint":
            let filesArr = item.t3Array("files")
            let filesOmitted = item.t3Bool("filesOmitted") == true
            let fileNames = filesArr.compactMap { $0.t3String("path") ?? $0.t3String("fileName") }
            let totals = item.field("filesTotal")
            let totalCount = totals?.t3Int("fileCount") ?? totals?.t3Int("count") ?? fileNames.count
            let additions = totals?.t3Int("additions") ?? filesArr.reduce(0) { $0 + ($1.t3Int("additions") ?? 0) }
            let deletions = totals?.t3Int("deletions") ?? filesArr.reduce(0) { $0 + ($1.t3Int("deletions") ?? 0) }
            guard totalCount > 0 || filesOmitted else { return nil }
            let event = CodeThreadEventInfo(
                eventKind: "checkpoint",
                title: title ?? "检查点",
                fileCount: totalCount,
                additions: additions,
                deletions: deletions,
                files: fileNames.isEmpty ? nil : fileNames,
                filesOmitted: filesOmitted
            )
            return make(
                role: "assistant",
                itemKind: "checkpoint",
                isContentOmitted: filesOmitted,
                threadEvent: event
            )

        case "user_input_request":
            guard let answerObj = item.field("questionAnswer"),
                  let answersMap = answerObj.field("answers")?.objectValue else {
                return nil
            }
            let questions = item.t3Array("questions")
            let qTextById = answerObj.field("questionTextById")?.objectValue ?? [:]
            func display(_ answer: CodeJSONValue, question: CodeJSONValue? = nil) -> String? {
                guard !answer.isNull else { return nil }
                let formatted = formatAnswerValue(answer)
                if !formatted.isEmpty { return formatted }
                if answer.stringValue != nil {
                    return question?.t3Array("options").first(where: { $0.t3String("value") == "" })?.t3String("label")
                        ?? "（空值）"
                }
                return "（未选择）"
            }
            var pairs: [CodeAnsweredQA] = []
            for q in questions {
                guard let qid = q.t3String("id"), let answer = answersMap[qid],
                      let value = display(answer, question: q) else { continue }
                let label = q.t3String("header") ?? q.t3String("question") ?? qTextById[qid]?.stringValue ?? qid
                pairs.append(CodeAnsweredQA(question: label, answer: value))
            }
            if pairs.isEmpty {
                for (qid, answer) in answersMap.sorted(by: { $0.key < $1.key }) {
                    if let value = display(answer) {
                        pairs.append(CodeAnsweredQA(question: qTextById[qid]?.stringValue ?? qid, answer: value))
                    }
                }
            }
            guard !pairs.isEmpty else { return nil }
            let event = CodeThreadEventInfo(
                eventKind: "user_input_answered",
                title: title ?? "已回答提问",
                answeredPairs: pairs
            )
            return make(role: "assistant", itemKind: "user_input_answered", threadEvent: event)

        case "approval_request":
            guard status != "pending" else { return nil }
            let requestKind = item.t3String("requestKind") ?? "permission"
            let prompt = item.t3String("prompt") ?? item.t3String("reason")
            let decision = item.t3String("decision") ?? status
            let event = CodeThreadEventInfo(
                eventKind: "approval_resolved",
                title: title ?? kindLabel(requestKind),
                summary: prompt,
                outcome: decision
            )
            return make(role: "assistant", itemKind: "approval_resolved", threadEvent: event)

        case "system_notice":
            guard let message = item.t3String("message"), !message.isEmpty else { return nil }
            let mcpSignIn: CodeMcpSignInNotice? = item.field("mcpSignIn").flatMap { obj in
                guard let server = obj.t3String("server"), !server.isEmpty else { return nil }
                return CodeMcpSignInNotice(server: server, requested: obj.t3Bool("requested") == true)
            }
            return make(role: "notice", text: message, mcpSignIn: mcpSignIn)

        case "error":
            let failure = item.field("failure")
            let message = failure?.t3String("message") ?? "运行出错"
            let retry = item.field("retry")
            let detail = CodeErrorDetail(
                failureClass: failure?.t3String("class"),
                verificationUrl: failure?.t3String("verificationUrl"),
                retryAttempt: retry?.t3Int("attempt"),
                retryMaxAttempts: retry?.t3Int("maxAttempts"),
                retryDelayMs: retry?.t3Int("retryDelayMs")
            )
            let hasDetail = detail.verificationUrl != nil || detail.retryAttempt != nil || detail.failureClass != nil
            return make(role: "notice", text: "⚠️ \(message)", errorDetail: hasDetail ? detail : nil)

        case "compaction":
            let before = item.t3Int("beforeTokenCount")
            let after = item.t3Int("afterTokenCount")
            var text = "上下文已压缩"
            if let before, let after {
                text += "（\(before.formatted()) → \(after.formatted()) tokens）"
            }
            let summary = item.t3String("summary")
            return make(role: "compaction", text: text, compactionSummary: (summary?.isEmpty == false) ? summary : nil)

        case "run_interrupt_request", "run_interrupt_result":
            guard let message = item.t3String("message"), !message.isEmpty else { return nil }
            return make(role: "notice", text: message)

        default:
            return nil
        }
    }

    /// 对齐 T3 `hae(item)`：识别 `html_render` 工具产出，兼容直出对象与 MCP `content[].text` 嵌套 JSON。
    static func extractHTMLRender(
        toolName: String,
        output: CodeJSONValue?,
        input: CodeJSONValue?
    ) -> CodeHTMLRender? {
        let lower = toolName.lowercased()
        let isHTMLRenderTool = lower == "html_render"
            || lower == "execute"
            || lower.hasSuffix("__html_render")
            || lower.hasSuffix(".html_render")
        guard isHTMLRenderTool, let output else { return nil }
        guard let payload = unwrapToolOutputPayload(output, matchingKey: "htmlRender"),
              payload.t3Bool("isError") != true,
              let renderObj = payload.field("htmlRender"),
              let attachmentId = renderObj.t3String("attachmentId"),
              !attachmentId.isEmpty else {
            return nil
        }
        let title = renderObj.t3String("title") ?? input?.t3String("title")
        let height = renderObj.t3Int("height") ?? input?.t3Int("height")
        let heights: [CodeHTMLRenderHeightSample] = renderObj.t3Array("heights").compactMap { entry in
            guard let pair = entry.arrayValue, pair.count >= 2,
                  let w = pair[0].intValue, let h = pair[1].intValue,
                  w > 0, h > 0 else { return nil }
            return CodeHTMLRenderHeightSample(width: w, height: h)
        }
        return CodeHTMLRender(
            attachmentId: attachmentId,
            title: title,
            height: height,
            heights: heights.isEmpty ? nil : heights
        )
    }

    /// 对齐 T3 `send_to_user` / `sentMessage`：把 `output.sentMessage` 提升为助手正文。
    static func extractSentMessage(output: CodeJSONValue?) -> String? {
        guard let output, let payload = unwrapToolOutputPayload(output, matchingKey: "sentMessage") else { return nil }
        guard payload.t3Bool("isError") != true,
              let text = payload.t3String("sentMessage")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        return text
    }

    /// 对齐 T3 `t3McpApp`：识别 MCP App 嵌入式视图元数据。
    static func extractMcpApp(
        toolName: String,
        output: CodeJSONValue?,
        input: CodeJSONValue?
    ) -> CodeMcpAppRender? {
        guard let output, let payload = unwrapToolOutputPayload(output, matchingKey: "t3McpApp") else { return nil }
        guard payload.t3Bool("isError") != true,
              let appObj = payload.field("t3McpApp"),
              let uri = appObj.t3String("resourceUri") ?? appObj.t3String("uri"),
              !uri.isEmpty else {
            return nil
        }
        return CodeMcpAppRender(
            resourceUri: uri,
            server: appObj.t3String("server"),
            toolName: appObj.t3String("toolName") ?? toolName,
            title: appObj.t3String("title") ?? input?.t3String("title"),
            height: appObj.t3Int("height"),
            toolInputJSON: input.map { jsonText($0) },
            toolOutputJSON: jsonText(output)
        )
    }

    /// 对齐 T3 `t3_widget_set`：识别 `output.widget.id` 或 `output.homeWidgetId`。
    static func extractHomeWidget(output: CodeJSONValue?, input: CodeJSONValue?) -> CodeHomeWidgetRef? {
        guard let output else { return nil }
        let payload = unwrapToolOutputPayload(output, matchingKey: "widget")
            ?? unwrapToolOutputPayload(output, matchingKey: "homeWidgetId")
        guard let payload, payload.t3Bool("isError") != true else { return nil }
        let widgetObj = payload.field("widget")
        guard let widgetId = widgetObj?.t3String("id") ?? payload.t3String("homeWidgetId"),
              !widgetId.isEmpty else { return nil }
        let title = widgetObj?.t3String("title") ?? input?.t3String("title")
        return CodeHomeWidgetRef(widgetId: widgetId, title: title)
    }

    /// 对齐 T3 `preview_recording_stop`：识别录屏视频附件。
    static func extractPreviewRecording(toolName: String, output: CodeJSONValue?) -> CodeTimelineAttachment? {
        let lower = toolName.lowercased()
        guard lower == "preview_recording_stop" || lower.hasSuffix("__preview_recording_stop") || lower.hasSuffix(".preview_recording_stop"),
              let output else { return nil }
        let payload = unwrapToolOutputPayload(output, matchingKey: "attachment")
            ?? unwrapToolOutputPayload(output, matchingKey: "recording")
            ?? unwrapToolOutputPayload(output, matchingKey: "attachmentId")
            ?? unwrapToolOutputPayload(output, matchingKey: "path")
            ?? output
        guard payload.t3Bool("isError") != true else { return nil }
        if let attObj = payload.field("attachment") ?? payload.field("videoAttachment") ?? payload.field("recording"),
           let parsed = attachment(attObj) {
            return parsed
        }
        if let attachmentId = payload.t3String("attachmentId"), !attachmentId.isEmpty {
            let name = payload.t3String("fileName") ?? payload.t3String("name") ?? "preview-recording.mp4"
            let mime = payload.t3String("mimeType") ?? "video/mp4"
            return CodeTimelineAttachment(kind: "video", name: name, mimeType: mime, id: attachmentId, sizeBytes: payload.t3Int("sizeBytes"))
        }
        if let path = payload.t3String("path") ?? payload.t3String("filePath"), !path.isEmpty {
            let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
            let mime = ext == "webm" ? "video/webm" : (ext == "mov" ? "video/quicktime" : "video/mp4")
            return CodeTimelineAttachment(kind: "video", name: path, mimeType: mime, id: nil, sizeBytes: payload.t3Int("sizeBytes"))
        }
        return nil
    }

    private static func extractViewedImages(item: CodeJSONValue, id: String) -> [CodeToolOutputImage] {
        var paths: [String] = []
        if let single = item.t3String("viewedImagePath"), !single.isEmpty {
            paths.append(single)
        }
        for entry in item.t3Array("viewedImagePaths") {
            if let p = entry.stringValue, !p.isEmpty, !paths.contains(p) {
                paths.append(p)
            }
        }
        return paths.enumerated().map { idx, path in
            CodeToolOutputImage(
                id: "\(id)-viewed-\(idx)",
                path: path,
                label: URL(fileURLWithPath: path).lastPathComponent
            )
        }
    }

    private static func extractToolOutputImages(output: CodeJSONValue?, id: String) -> [CodeToolOutputImage] {
        guard let output else { return [] }
        var images: [CodeToolOutputImage] = []
        let contentArray = output.t3Array("content")
        for (idx, part) in contentArray.enumerated() {
            guard part.t3String("type") == "image" else { continue }
            let data = part.t3String("data")
            let mime = part.t3String("mimeType") ?? "image/png"
            let attId = part.t3String("attachmentId")
            let path = part.t3String("path")
            if data != nil || attId != nil || path != nil {
                images.append(CodeToolOutputImage(
                    id: "\(id)-outimg-\(idx)",
                    attachmentId: attId,
                    path: path,
                    mimeType: mime,
                    dataBase64: data,
                    label: part.t3String("name") ?? part.t3String("alt")
                ))
            }
        }
        if let singlePath = output.t3String("imagePath") ?? output.t3String("screenshotPath"), !singlePath.isEmpty {
            images.append(CodeToolOutputImage(
                id: "\(id)-outimg-path",
                path: singlePath,
                label: URL(fileURLWithPath: singlePath).lastPathComponent
            ))
        }
        if let attId = output.t3String("imageAttachmentId"), !attId.isEmpty {
            images.append(CodeToolOutputImage(
                id: "\(id)-outimg-att",
                attachmentId: attId,
                mimeType: "image/png",
                label: "图片输出"
            ))
        }
        return images
    }

    private static func extractDelegatedThread(
        output: CodeJSONValue?,
        input: CodeJSONValue?
    ) -> (threadId: String, title: String?)? {
        guard let output else { return nil }
        let payload = unwrapToolOutputPayload(output, matchingKey: "thread")
            ?? unwrapToolOutputPayload(output, matchingKey: "childThreadId")
            ?? output
        if let threadObj = payload.field("thread"),
           let tid = threadObj.t3String("threadId") ?? threadObj.t3String("id"),
           !tid.isEmpty {
            return (tid, threadObj.t3String("title") ?? input?.t3String("title"))
        }
        if let tid = payload.t3String("childThreadId"), !tid.isEmpty {
            return (tid, payload.t3String("title") ?? input?.t3String("title"))
        }
        return nil
    }

    private static func formatFileSearchResults(_ value: CodeJSONValue?) -> String {
        guard let results = value?.arrayValue, !results.isEmpty else { return jsonText(value) }
        var lines: [String] = []
        for entry in results.prefix(120) {
            if let fileName = entry.t3String("fileName") ?? entry.t3String("path") {
                var loc = fileName
                if let line = entry.t3Int("line") {
                    loc += ":\(line)"
                    if let col = entry.t3Int("column") { loc += ":\(col)" }
                }
                if let preview = entry.t3String("preview")?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
                    lines.append("\(loc)  \(preview)")
                } else {
                    lines.append(loc)
                }
            } else if let str = entry.stringValue, !str.isEmpty {
                lines.append(str)
            }
        }
        if results.count > 120 {
            lines.append("… 共 \(results.count) 条匹配")
        }
        return lines.isEmpty ? jsonText(value) : lines.joined(separator: "\n")
    }

    private static func formatWebSearchResults(_ value: CodeJSONValue?) -> String {
        guard let results = value?.arrayValue, !results.isEmpty else { return jsonText(value) }
        var lines: [String] = []
        for (idx, entry) in results.prefix(40).enumerated() {
            let title = entry.t3String("title")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let url = entry.t3String("url")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = entry.t3String("snippet")?.trimmingCharacters(in: .whitespacesAndNewlines)
            var row = "\(idx + 1). "
            if let title, !title.isEmpty, let url, !url.isEmpty {
                row += "[\(title)](\(url))"
            } else if let title, !title.isEmpty {
                row += title
            } else if let url, !url.isEmpty {
                row += url
            } else {
                continue
            }
            if let snippet, !snippet.isEmpty {
                row += "\n   \(snippet)"
            }
            lines.append(row)
        }
        return lines.isEmpty ? jsonText(value) : lines.joined(separator: "\n")
    }

    private static func formatAnswerValue(_ value: CodeJSONValue) -> String {
        if let str = value.stringValue { return str }
        if let arr = value.arrayValue {
            return arr.compactMap(\.stringValue).joined(separator: "、")
        }
        return jsonText(value)
    }

    private static func unwrapToolOutputPayload(_ output: CodeJSONValue, matchingKey: String) -> CodeJSONValue? {
        if output.t3Bool("isError") == true { return nil }
        if output.field(matchingKey) != nil { return output }
        if let text = output.stringValue, let parsed = decodeJSONString(text), parsed.field(matchingKey) != nil {
            return parsed
        }
        for part in output.t3Array("content") {
            if part.t3String("type") == "text",
               let text = part.t3String("text"),
               let parsed = decodeJSONString(text),
               parsed.field(matchingKey) != nil {
                return parsed
            }
        }
        return nil
    }

    private static func decodeJSONString(_ text: String) -> CodeJSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"), let data = trimmed.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CodeJSONValue.self, from: data)
    }

    // MARK: - 会话列表

    static func projectMap(shell: CodeJSONValue?) -> [String: CodeJSONValue] {
        guard let shell else { return [:] }
        var map: [String: CodeJSONValue] = [:]
        for project in shell.t3Array("projects") {
            if let id = project.t3String("id") { map[id] = project }
        }
        return map
    }

    static func providerLabels(config: CodeJSONValue?) -> [String: String] {
        guard let config else { return [:] }
        var map: [String: String] = [:]
        for provider in config.t3Array("providers") {
            guard let id = provider.t3String("instanceId") else { continue }
            map[id] = provider.t3String("displayName") ?? id
        }
        return map
    }

    static func providerDrivers(config: CodeJSONValue?) -> [String: String] {
        guard let config else { return [:] }
        var map: [String: String] = [:]
        for provider in config.t3Array("providers") {
            guard let id = provider.t3String("instanceId"),
                  let driver = provider.t3String("driver"), !driver.isEmpty else { continue }
            map[id] = driver
        }
        return map
    }

    static func modelFullId(selection: CodeJSONValue?) -> String? {
        guard let selection, let model = selection.t3String("model") else { return nil }
        guard let instance = selection.t3String("instanceId"), !instance.isEmpty else { return model }
        return "\(instance)/\(model)"
    }

    static func isThinkingOption(_ id: String) -> Bool {
        T3ModelWire.reasoningOptionID(id)
    }

    static func thinkingLevel(selection: CodeJSONValue?, reasoningOptionId: String?) -> String? {
        for option in T3ModelWire.options(in: selection) {
            let optionId = option.t3String("id") ?? ""
            if let wanted = reasoningOptionId {
                guard optionId == wanted else { continue }
            } else {
                guard isThinkingOption(optionId) else { continue }
            }
            if let text = option.t3String("value")?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
            if let flag = option.t3Bool("value") { return flag ? "max" : "off" }
        }
        return nil
    }

    static func modelOptions(selection: CodeJSONValue?, reasoningOptionId: String?) -> [String: CodeJSONValue]? {
        var result: [String: CodeJSONValue] = [:]
        for option in T3ModelWire.options(in: selection) {
            guard let optionId = option.t3String("id"), !optionId.isEmpty,
                  let value = option.field("value") else { continue }
            if let wanted = reasoningOptionId {
                if optionId == wanted { continue }
            } else if isThinkingOption(optionId) {
                continue
            }
            result[optionId] = value
        }
        return result.isEmpty ? nil : result
    }

    /// 与 T3 的 `nOt` + `Yse` + `JK`（resolveThreadListStatus）同优先级：审批 > 提问 > 访客请求 > 运行/等待 > 失败/限额 > 就绪。
    static func listStatus(row: CodeJSONValue, pending: Bool) -> String {
        let req = row.field("pendingRuntimeRequest")
        let reqKind = req?.t3String("kind")
        let hasPendingApprovals = row.t3Bool("hasPendingApprovals") == true
            || (req != nil && reqKind != "user_input" && reqKind != "auth_refresh")
        let hasBgUserAction = row.t3Array("pendingBackgroundTasks").contains { $0.t3Bool("needsUserAction") == true }
        let hasPendingUserInput = row.t3Bool("hasPendingUserInput") == true
            || reqKind == "user_input"
            || hasBgUserAction
        if hasPendingApprovals { return "approval" }
        if hasPendingUserInput { return "input" }
        if (row.t3Int("pendingGuestMessageCount") ?? 0) > 0 { return "request" }

        guard let runtimeStatus = T3ShellRuntime.effectiveStatus(row: row) else {
            return pending ? "approval" : "ready"
        }
        if runtimeStatus == "running", row.t3Bool("blockedOnThreadWait") == true { return "waiting" }
        if runtimeStatus == "preparing" { return "preparing" }
        if ["queued", "starting", "running", "waiting"].contains(runtimeStatus) { return "working" }
        if runtimeStatus == "idle" { return "waiting" }
        if runtimeStatus == "failed" {
            return row.t3String("lastErrorClass") == "usage_limit" ? "limited" : "failed"
        }
        if pending { return "approval" }
        return "ready"
    }

    static func isRunning(row: CodeJSONValue) -> Bool {
        T3ShellRuntime.isRunning(row: row)
    }

    static func session(
        row: CodeJSONValue,
        project: CodeJSONValue?,
        providerLabel: String?,
        providerDriver: String? = nil,
        reasoningOptionId: String? = nil,
        archived: Bool
    ) -> CodeSessionSummary? {
        guard let id = row.t3String("id") else { return nil }
        let selection = row.field("modelSelection")
        let instanceId = row.t3String("providerInstanceId") ?? selection?.t3String("instanceId") ?? "t3"
        let cwd = row.t3String("worktreePath") ?? project?.t3String("workspaceRoot") ?? ""
        let projectName = project?.t3String("title")
            ?? (cwd.isEmpty ? "" : URL(fileURLWithPath: cwd).lastPathComponent)
        let latest = row.field("latestVisibleMessage")
        let pending = row.field("pendingRuntimeRequest") != nil

        var summary = CodeSessionSummary(
            id: id,
            engine: instanceId,
            cwd: cwd,
            projectName: projectName,
            title: { let raw = row.t3String("title") ?? ""; return raw.isEmpty ? "未命名会话" : (raw == "New thread" ? "新会话" : raw) }(),
            createdAt: row.t3String("createdAt") ?? "",
            updatedAt: row.t3String("updatedAt") ?? "",
            messageCount: row.t3Int("visibleItemCount") ?? row.t3Int("itemCount") ?? 0,
            model: modelFullId(selection: selection),
            thinkingLevel: thinkingLevel(selection: selection, reasoningOptionId: reasoningOptionId),
            modelOptions: modelOptions(selection: selection, reasoningOptionId: reasoningOptionId),
            running: isRunning(row: row),
            awaitingApproval: pending,
            activeClients: 1,
            clientKinds: ["ios"],
            gitBranch: row.t3String("branch"),
            gitAdded: 0,
            gitRemoved: 0,
            sessionPath: nil,
            preview: latest?.t3String("text") ?? "",
            contextTokens: nil,
            contextWindow: nil,
            archived: archived || row.t3String("archivedAt") != nil,
            readOnly: false
        )
        summary.engineLabel = providerLabel ?? instanceId
        summary.engineDriver = providerDriver
        summary.pinnedAt = row.t3String("pinnedAt")
        summary.pinOrderKey = row.t3String("pinOrderKey")
        summary.snoozedUntil = row.t3String("snoozedUntil")
        summary.settled = row.t3String("settledAt") != nil || row.t3String("settledOverride") == "settled"
        summary.unread = isUnread(row: row)
        summary.runtimeMode = row.t3String("runtimeMode")
        summary.interactionMode = row.t3String("interactionMode")
        summary.projectId = row.t3String("projectId")
        summary.listStatus = T3Mapping.listStatus(row: row, pending: pending)
        summary.lastError = row.t3String("lastError")
        summary.activityStartedAt = row.t3String("activityRunStartedAt")
            ?? row.t3String("latestRunStartedAt")
            ?? row.field("latestRun")?.t3String("startedAt")
        let lineage = row.t3Object("lineage")
        if lineage["relationshipToParent"]?.stringValue == "fork" {
            summary.forkParentId = lineage["parentThreadId"]?.stringValue
        } else if lineage["relationshipToParent"]?.stringValue == "subagent" {
            summary.subagentParentId = lineage["parentThreadId"]?.stringValue
        }
        if let runningSubagents = row.t3Int("runningSubagentCount"), runningSubagents > 0 {
            summary.runningSubagentCount = runningSubagents
        }
        summary.latestRunId = row.t3String("latestRunId")
            ?? row.field("latestRun")?.t3String("runId")
            ?? row.field("latestRun")?.t3String("id")
        summary.lastErrorClass = row.t3String("lastErrorClass")
        summary.usageLimitResetAt = row.t3String("usageLimitResetAt")
        if let recovery = row.field("limitRecovery"),
           let runId = recovery.t3String("runId"),
           let resetAt = recovery.t3String("resetAt") {
            summary.limitRecovery = CodeLimitRecovery(
                runId: runId,
                resetAt: resetAt,
                autoResume: recovery.t3Bool("autoResume") ?? false,
                snooze: recovery.t3Bool("snooze"),
                requestId: recovery.t3String("requestId")
            )
        }
        return summary
    }

    /// T3 的 schedule 是个判别联合，转成一句人读的说明。
    static func scheduleText(_ value: CodeJSONValue?) -> String {
        guard let value else { return "未设定" }
        switch value.t3String("type") ?? "" {
        case "interval":
            let ms = value.t3Int("everyMs") ?? 0
            let minutes = max(1, ms / 60_000)
            if minutes < 60 { return "每 \(minutes) 分钟" }
            if minutes % 60 == 0 && minutes < 1440 { return "每 \(minutes / 60) 小时" }
            let days = minutes / 1440
            return days * 1440 == minutes ? "每 \(days) 天" : "每 \(minutes) 分钟"
        case "fixed_time":
            let time = value.t3String("timeOfDay") ?? ""
            let names = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            let weekdays = value.t3Array("weekdays").compactMap { $0.intValue }
                .sorted()
                .compactMap { $0 >= 0 && $0 < 7 ? names[$0] : nil }
            return weekdays.isEmpty ? "每天 \(time)" : "\(weekdays.joined(separator: "、")) \(time)"
        case "webhook": return "Webhook 触发"
        case "once":
            return "执行一次 \(value.t3String("runAt") ?? "")"
        default:
            return "未设定"
        }
    }

    static func scheduledTask(_ row: CodeJSONValue) -> CodeScheduledTask? {
        guard let id = row.t3String("id"), let title = row.t3String("title") else { return nil }
        var fields = row.objectValue?.filter {
            ["id","schedule","projectId","workspaceStrategy","modelSelection","runtimeMode","interactionMode","updatedAt"].contains($0.key)
        } ?? [:]
        if let raw = row.field("schedule"), let normalized = T3ScheduledTaskEdit.schedule(raw) { fields["schedule"] = normalized }
        let status = row.t3String("lastRunStatus")
        return CodeScheduledTask(
            id: id, title: title, prompt: row.t3String("prompt") ?? "", enabled: row.t3Bool("enabled") ?? false,
            scheduleText: scheduleText(fields["schedule"]), definition: .object(fields),
            nextRunAt: row.t3String("nextRunAt"),
            lastRunStatus: status == "succeeded" && row.t3Bool("lastRunQueued") == true ? "已排队" : status,
            lastRunError: row.t3String("lastRunError"), runCount: row.t3Int("runCount") ?? 0
        )
    }

    static func projects(shell: CodeJSONValue?, sessions: [CodeSessionSummary]) -> [CodeProject] {
        guard let shell else { return [] }
        var counts: [String: Int] = [:]
        var latest: [String: String] = [:]
        for session in sessions where session.archived != true {
            guard let id = session.projectId else { continue }
            latest[id] = max(latest[id] ?? "", session.updatedAt)
            counts[id, default: 0] += 1
        }
        return shell.t3Array("projects").compactMap { row in
            guard let id = row.t3String("id") else { return nil }
            let root = row.t3String("workspaceRoot") ?? ""
            var icon: CodeProjectIcon? = nil
            if let iconRow = row.field("projectIcon"),
               let kindRaw = iconRow.t3String("kind"),
               let kind = CodeProjectIcon.Kind(rawValue: kindRaw) {
                icon = CodeProjectIcon(
                    kind: kind,
                    name: iconRow.t3String("name"),
                    text: iconRow.t3String("text"),
                    emoji: iconRow.t3String("emoji"),
                    color: iconRow.t3String("color")
                )
            }
            return CodeProject(
                id: id,
                title: row.t3String("title") ?? (root.isEmpty ? "未命名项目" : URL(fileURLWithPath: root).lastPathComponent),
                workspaceRoot: root,
                pinned: row.t3String("pinnedAt") != nil || row.t3Bool("pinned") == true,
                sessionCount: counts[id] ?? 0,
                faviconPath: row.t3String("faviconPath"),
                icon: icon
            )
        }
        .sorted { lhs, rhs in
            if lhs.pinned != rhs.pinned { return lhs.pinned }
            // T3 默认按项目最新活动排序，不按标题。
            let left = latest[lhs.id] ?? ""
            let right = latest[rhs.id] ?? ""
            if left != right { return left > right }
            let titles = lhs.title.localizedStandardCompare(rhs.title)
            return titles == .orderedSame ? lhs.id < rhs.id : titles == .orderedAscending
        }
    }

    /// 对齐 T3 `KK(e)`：中断/取消或静默轮次不标未读；其余按最近一轮结束时间晚于 `lastVisitedAt` 判定。
    private static func isUnread(row: CodeJSONValue) -> Bool {
        let status = row.field("latestRun")?.t3String("status") ?? row.t3String("status")
        guard status != "interrupted", status != "cancelled",
              row.t3Bool("latestRunQuiet") != true,
              let completed = row.t3String("latestRunCompletedAt") ?? row.field("latestRun")?.t3String("completedAt") else { return false }
        // T3 的 isUnread：没访问记录就算已读，否则从未点开过的线程会全部亮未读。
        guard let visited = row.t3String("lastVisitedAt") else { return false }
        return timestamp(completed) > timestamp(visited)
    }

    private static func timestamp(_ raw: String) -> TimeInterval {
        ClaudeDateParser.parse(raw)?.timeIntervalSince1970 ?? 0
    }

    /// 与 T3 的 isListedThreadLineage 一致：子代理、旁聊、工作流步骤线程不单独列（分叉 fork 要列）。
    private static func isHiddenLineage(_ row: CodeJSONValue) -> Bool {
        let lineage = row.t3Object("lineage")
        if lineage["relationshipToParent"]?.stringValue == "subagent" { return true }
        if lineage["sideChat"]?.boolValue == true { return true }
        if lineage["workflowStep"]?.boolValue == true { return true }
        return false
    }

    private static func activeSubagent(_ summary: CodeSessionSummary) -> Bool {
        summary.running || summary.listStatus == "working" || summary.listStatus == "preparing"
    }

    private static func projectShellRow(
        _ row: CodeJSONValue, project: CodeJSONValue?, label: String?, driver: String?, archived: Bool
    ) -> CodeSessionSummary? {
        let lineage = row.t3Object("lineage")
        let subagent = lineage["relationshipToParent"]?.stringValue == "subagent"
        let parentID = lineage["parentThreadId"]?.stringValue ?? ""
        if subagent ? parentID.isEmpty : isHiddenLineage(row) { return nil }
        return session(row: row, project: project, providerLabel: label, providerDriver: driver, archived: archived)
    }

    fileprivate static func primeShellRowCache(
        shell: CodeJSONValue,
        config: CodeJSONValue?,
        previous: [String: CodeSessionSummary],
        cache: inout T3ShellRowCache?
    ) {
        let projects = projectMap(shell: shell)
        let labels = providerLabels(config: config)
        let drivers = providerDrivers(config: config)
        for archived in [false, true] {
            for row in shell.t3Array(archived ? "archivedThreads" : "threads") {
                guard let id = row.t3String("id") else { continue }
                let instanceID = row.t3String("providerInstanceId") ?? ""
                cache?.seed(.init(id: id, archived: archived), row: row,
                            project: projects[row.t3String("projectId") ?? ""], label: labels[instanceID],
                            driver: drivers[instanceID], visible: previous[id] != nil)
            }
        }
    }

    private static func shellThreads(
        shell: CodeJSONValue?,
        config: CodeJSONValue?,
        previous: [String: CodeSessionSummary] = [:],
        rowCache: inout T3ShellRowCache?
    ) -> (sessions: [CodeSessionSummary], subagents: [String: [CodeSessionSummary]]) {
        guard let shell else { return ([], [:]) }
        let projects = projectMap(shell: shell)
        let labels = providerLabels(config: config)
        let drivers = providerDrivers(config: config)
        let liveRows = shell.t3Array("threads")
        let archivedRows = shell.t3Array("archivedThreads")
        let rowCount = liveRows.count + archivedRows.count
        let useCache = rowCache != nil && rowCount <= T3ShellRowCache.maximumRows
        var retained: Set<T3ShellRowCache.Key> = []
        var duplicates: Set<String> = []
        if useCache { retained.reserveCapacity(rowCount) }
        var primary: [CodeSessionSummary] = []
        var children: [String: [CodeSessionSummary]] = [:]

        func collect(_ rows: [CodeJSONValue], archived: Bool) {
            for row in rows {
                let instanceID = row.t3String("providerInstanceId") ?? ""
                let project = projects[row.t3String("projectId") ?? ""]
                let label = labels[instanceID]
                let driver = drivers[instanceID]
                func build() -> CodeSessionSummary? {
                    projectShellRow(row, project: project, label: label, driver: driver, archived: archived)
                }
                let summary: CodeSessionSummary?
                if useCache, let id = row.t3String("id") {
                    let key = T3ShellRowCache.Key(id: id, archived: archived)
                    let repeated = !retained.insert(key).inserted
                        || retained.contains(.init(id: id, archived: !archived))
                    if repeated { duplicates.insert(id) }
                    summary = rowCache?.read(
                        key, row: row, project: project, label: label, driver: driver,
                        previous: previous[id], duplicateInThisFrame: repeated, build: build
                    )
                } else {
                    summary = build()
                }
                guard let summary else { continue }
                if let parentID = summary.subagentParentId { children[parentID, default: []].append(summary) }
                else { primary.append(summary) }
            }
        }
        collect(liveRows, archived: false)
        collect(archivedRows, archived: true)
        if useCache { rowCache?.finish(retaining: retained, duplicates: duplicates) }
        else { rowCache?.removeAll() }

        var activeCounts: [String: Int] = [:]
        for (parentId, list) in children {
            activeCounts[parentId] = list.reduce(0) { $0 + (activeSubagent($1) ? 1 : 0) }
            children[parentId] = list.sorted { lhs, rhs in
                if activeSubagent(lhs) != activeSubagent(rhs) { return activeSubagent(lhs) }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.id < rhs.id
            }
        }
        for index in primary.indices {
            let id = primary[index].id
            guard let list = children[id], !list.isEmpty else { continue }
            primary[index].subagentCount = list.count
            primary[index].runningSubagentCount = max(primary[index].runningSubagentCount ?? 0, activeCounts[id] ?? 0)
        }
        return (primary, children)
    }

    static func subagentsByParent(shell: CodeJSONValue?, config: CodeJSONValue?) -> [String: [CodeSessionSummary]] {
        var uncached: T3ShellRowCache?
        return shellThreads(shell: shell, config: config, rowCache: &uncached).subagents
    }

    static func sessions(shell: CodeJSONValue?, config: CodeJSONValue?) -> [CodeSessionSummary] {
        var uncached: T3ShellRowCache?
        return shellThreads(shell: shell, config: config, rowCache: &uncached).sessions
    }

    static func shellPresentation(
        shell: CodeJSONValue,
        config: CodeJSONValue?,
        label: String
    ) -> T3ShellPresentation {
        var uncached: T3ShellRowCache?
        return shellPresentation(shell: shell, config: config, label: label, rowCache: &uncached)
    }

    fileprivate static func shellPresentation(
        shell: CodeJSONValue,
        config: CodeJSONValue?,
        label: String,
        previous: [String: CodeSessionSummary] = [:],
        rowCache: inout T3ShellRowCache?
    ) -> T3ShellPresentation {
        let threads = shellThreads(shell: shell, config: config, previous: previous, rowCache: &rowCache)
        // Same chronological order as the mounted Code store. Pins are rendered by the existing sidebar.
        let visible = threads.sessions.sorted {
            if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
            return $0.id < $1.id
        }
        var byID: [String: CodeSessionSummary] = [:]
        var activeIDs: Set<String> = []
        for child in threads.subagents.values.joined() { byID[child.id] = child }
        for session in visible {
            byID[session.id] = session
            if session.archived != true { activeIDs.insert(session.id) }
        }
        return T3ShellPresentation(
            status: hostStatus(config: config, label: label.isEmpty ? nil : label,
                               threads: shell.t3Array("threads") + shell.t3Array("archivedThreads"), ok: true),
            list: CodeSessionsListResponse(sessions: visible, unavailableEngines: nil,
                                          projects: projects(shell: shell, sessions: visible),
                                          subagentsByParent: threads.subagents),
            byID: byID,
            activeIDs: activeIDs
        )
    }

    // MARK: - 审批 / 提问

    static func approval(
        request: CodeJSONValue,
        item: CodeJSONValue?,
        threadId: String
    ) -> ApprovalContext? {
        guard let id = request.t3String("id"), request.t3String("status") == "pending" else { return nil }
        let kind = request.t3String("kind") ?? "permission"
        let createdAt = request.t3String("createdAt") ?? ""
        let capability = request.field("responseCapability")
        guard capability?.t3String("type") != "not_resumable" else { return nil }

        if kind == "user_input" || item?.t3String("type") == "user_input_request" {
            guard let item, item.t3String("type") == "user_input_request" else { return nil }
            let questions = item.t3Array("questions").compactMap(question)
            let first = questions.first
            var values: [String: String] = [:]
            for option in first?.options ?? [] { values[option.label] = option.value }
            let labels = first?.options.map(\.label) ?? []
            let allowsCustom = first?.allowCustomAnswer ?? true
            let method = labels.isEmpty || allowsCustom ? "input" : "select"
            var request = CodeApprovalRequest(
                id: id,
                sessionId: threadId,
                method: method,
                title: first?.header ?? "智能体在问你",
                message: first?.prompt ?? "",
                options: labels,
                placeholder: "输入回复内容",
                prefill: first?.initialAnswer ?? "",
                createdAt: createdAt
            )
            request.questions = questions
            return ApprovalContext(
                request: request,
                kind: "user_input",
                decisions: [:],
                questionId: first?.id,
                answerValues: values,
                supportsFeedback: false
            )
        }

        let optionValues = item?.field("options")?.arrayValue ?? request.t3Array("options")
        let names = ["accept": "允许一次", "acceptForSession": "本会话允许",
                     "acceptAlways": "始终允许", "decline": "拒绝", "cancel": "取消"]
        var decisions: [String: String] = [:]
        var warnings: [String: String] = [:]
        var labels: [String] = []
        for option in optionValues {
            guard let decision = option.t3String("decision"), let name = names[decision] else { continue }
            let raw = option.t3String("label") ?? name
            let label = raw == name ? name : "\(name) · \(raw)"
            guard decisions[label] == nil else { continue }
            labels.append(label)
            decisions[label] = decision
            warnings[label] = option.t3String("warning")
        }
        // 无显式选项时沿用桌面默认动作。未知选项不能降级成普通确认。
        if item?.t3String("type") == "approval_request",
           item?.objectValue?["options"] == nil, request.objectValue?["options"] == nil,
           let action = item?.t3String("requestKind") ?? request.t3String("kind"),
           ["command", "file-read", "file-change", "mcp-elicitation", "permission"].contains(action) {
            for key in ["decline", "acceptForSession", "accept", "cancel"] {
                if let name = names[key] { labels.append(name); decisions[name] = key }
            }
        }
        let title = item?.t3String("title")
            ?? item?.t3String("prompt")
            ?? kindLabel(kind)
        let elicitation = item?.field("elicitation") ?? request.field("elicitation")
        let elicitationMode = elicitation?.t3String("mode")
        let elicitationUrl = elicitation?.t3String("url")
        let mcpFormFields = extractMcpFormFields(from: elicitation?.field("requestedSchema"))
        return ApprovalContext(
            request: CodeApprovalRequest(
                id: id,
                sessionId: threadId,
                method: mcpFormFields.isEmpty ? "select" : "mcp_form",
                title: title,
                message: elicitation?.t3String("message") ?? item?.t3String("prompt") ?? item?.t3String("reason") ?? "",
                options: labels,
                placeholder: "",
                prefill: "",
                createdAt: createdAt,
                optionWarnings: warnings,
                mcpFormFields: mcpFormFields.isEmpty ? nil : mcpFormFields,
                elicitationUrl: elicitationUrl,
                elicitationMode: elicitationMode
            ),
            kind: kind,
            decisions: decisions,
            questionId: nil,
            answerValues: [:],
            supportsFeedback: capability?.t3String("type") == "live" && capability?.t3Bool("supportsFeedback") == true
        )
    }

    private static func extractMcpFormFields(from schema: CodeJSONValue?) -> [CodeMcpFormField] {
        guard let properties = schema?.field("properties")?.objectValue, !properties.isEmpty else { return [] }
        let requiredSet = Set(schema?.t3Array("required").compactMap(\.stringValue) ?? [])
        return properties.keys.sorted().compactMap { (name) -> CodeMcpFormField? in
            guard let prop = properties[name] else { return nil }
            let rawType = prop.t3String("type") ?? "string"
            let enumVals = prop.t3Array("enum").compactMap(\.stringValue)
            let enumNames = prop.t3Array("enumNames").compactMap(\.stringValue)
            let fieldType = enumVals.isEmpty ? rawType : "enum"
            let defaultStr: String? = prop.field("default").flatMap { def in
                if let s = def.stringValue { return s }
                if let b = def.boolValue { return b ? "true" : "false" }
                if let i = def.intValue { return String(i) }
                if case .double(let d) = def { return String(d) }
                return nil
            }
            return CodeMcpFormField(
                name: name,
                title: prop.t3String("title") ?? name,
                detail: prop.t3String("description"),
                fieldType: fieldType,
                required: requiredSet.contains(name),
                enumValues: enumVals.isEmpty ? nil : enumVals,
                enumNames: enumNames.isEmpty ? nil : enumNames,
                defaultValue: defaultStr
            )
        }
    }

    private static func question(_ value: CodeJSONValue) -> CodeQuestion? {
        guard let id = value.t3String("id") else { return nil }
        let options = value.t3Array("options").compactMap { option -> CodeQuestionOption? in
            guard let label = option.t3String("label") else { return nil }
            return CodeQuestionOption(
                label: label,
                detail: option.t3String("description") ?? "",
                value: option.t3String("value") ?? label,
                preview: option.t3String("preview")
            )
        }
        return CodeQuestion(
            id: id,
            header: value.t3String("header") ?? "",
            prompt: value.t3String("question") ?? "",
            options: options,
            multiSelect: value.t3Bool("multiSelect") ?? false,
            minSelections: value.t3Int("minSelections") ?? 0,
            allowCustomAnswer: value.t3Bool("allowCustomAnswer") ?? true,
            required: value.t3Bool("required") ?? false,
            initialAnswer: value.t3String("initialAnswer") ?? ""
        )
    }

    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "command": return "命令执行确认"
        case "file-read": return "读取文件确认"
        case "file-change": return "文件修改确认"
        case "mcp-elicitation": return "MCP 请求"
        case "permission": return "权限确认"
        case "dynamic_tool_call": return "工具调用确认"
        case "user_input": return "需要输入"
        case "auth_refresh": return "登录状态需要刷新"
        default: return "需要确认"
        }
    }

    static func pendingApprovals(projection: CodeJSONValue?, threadId: String) -> [ApprovalContext] {
        guard let projection else { return [] }
        var itemsByRequestId: [String: CodeJSONValue] = [:]
        for item in projection.t3Array("turnItems") + projection.t3Array("visibleTurnItems").compactMap({ $0.field("item") }) {
            if let requestId = item.t3String("requestId") { itemsByRequestId[requestId] = item }
        }
        return projection.t3Array("runtimeRequests").compactMap { request in
            guard let id = request.t3String("id") else { return nil }
            return approval(request: request, item: itemsByRequestId[id], threadId: threadId)
        }
    }

    // MARK: - 模型 / 命令 / 主机

    static func descriptors(model: CodeJSONValue) -> [CodeJSONValue] {
        model.field("capabilities")?.t3Array("optionDescriptors") ?? []
    }

    static func optionDescriptors(model: CodeJSONValue) -> [CodeModelOptionDescriptor] {
        descriptors(model: model).compactMap { raw in
            guard let id = raw.t3String("id"), !id.isEmpty else { return nil }
            let label = raw.t3String("label") ?? id
            let type = raw.t3String("type") ?? "select"
            let role = raw.t3String("role")
            let choices: [CodeModelOptionChoice] = raw.t3Array("options").compactMap { item in
                guard let choiceID = item.t3String("id"), !choiceID.isEmpty else { return nil }
                let choiceLabel = item.t3String("label") ?? choiceID
                return CodeModelOptionChoice(id: choiceID, label: choiceLabel, isDefault: item.t3Bool("isDefault"))
            }
            return CodeModelOptionDescriptor(
                id: id,
                label: label,
                type: type,
                role: role,
                options: choices.isEmpty ? nil : choices,
                currentValue: raw.field("currentValue")
            )
        }
    }

    static func reasoningDescriptor(model: CodeJSONValue) -> CodeJSONValue? {
        let list = descriptors(model: model)
        if let match = list.first(where: { $0.t3String("role") == "reasoning" }) { return match }
        return list.first(where: { isThinkingOption($0.t3String("id") ?? "") })
    }

    static func thinkingMap(descriptor: CodeJSONValue) -> [String: String?] {
        if descriptor.t3String("type") == "boolean" {
            let id = descriptor.t3String("id") ?? "thinking"
            return ["off": id, "max": id]
        }
        var map: [String: String?] = [:]
        for option in descriptor.t3Array("options") {
            guard let id = option.t3String("id"), let canonical = canonicalThinkingLevel(id) else { continue }
            map[canonical] = id
        }
        return map
    }

    /// 界面给的是规范档位（off/low/medium/high/max），这里换回 T3 的选项 id。
    static func thinkingOption(canonical: String, descriptor: CodeJSONValue?) -> (id: String, value: CodeJSONValue)? {
        T3ModelWire.replaceReasoning(requested: canonical, descriptor: descriptor, options: [])?.first
            .flatMap { option in
                guard let id = option.t3String("id"), let value = option.field("value") else { return nil }
                return (id, value)
            }
    }

    static func settings(_ config: CodeJSONValue) -> CodeJSONValue? {
        config.field("settings") ?? config.field("sparseSettings")
    }

    static func modelCatalog(config: CodeJSONValue) -> CodeModelCatalog {
        let settings = settings(config)
        var result: [CodeModelOption] = []
        for item in config.t3Array("providers") {
            guard let instanceId = item.t3String("instanceId") else { continue }
            let preferences = settings?.field("providerModelPreferences")?.field(instanceId)
            let hidden = Set(preferences?.t3Array("hiddenModels").compactMap(\.stringValue) ?? [])
            let order = preferences?.t3Array("modelOrder").compactMap(\.stringValue) ?? []
            let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
            var seen = Set<String>()
            var models = item.t3Array("models").filter { model in
                guard let slug = model.t3String("slug"), !slug.isEmpty else { return false }
                return seen.insert(slug).inserted
            }
            if (item.t3String("driver") ?? instanceId) != "antigravity" {
                let custom = settings?.field("providerInstances")?.field(instanceId)?.field("config")?.t3Array("customModels") ?? []
                for entry in custom {
                    guard let slug = (entry.stringValue ?? entry.t3String("slug"))?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !slug.isEmpty, slug.count <= 256, seen.insert(slug).inserted else { continue }
                    var fields = entry.objectValue ?? [:]
                    fields["slug"] = .string(slug)
                    fields["isCustom"] = .bool(true)
                    models.append(.object(fields))
                }
            }
            // 同一优先级保持服务端顺序。排序键和隐藏规则均按实例隔离。
            if !rank.isEmpty {
                models.sort { rank[$0.t3String("slug") ?? ""] ?? Int.max < (rank[$1.t3String("slug") ?? ""] ?? Int.max) }
            }
            for model in models {
                guard let slug = model.t3String("slug") else { continue }
                let descriptor = reasoningDescriptor(model: model)
                let parsedDescriptors = optionDescriptors(model: model)
                let tmap = descriptor.map(thinkingMap)
                let hasReasoning = !(tmap?.isEmpty ?? true) || parsedDescriptors.contains(where: \.isReasoning)
                let defaultThinking: String? = {
                    if let text = descriptor?.t3String("currentValue")?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !text.isEmpty {
                        return text
                    }
                    if let flag = descriptor?.field("currentValue")?.boolValue {
                        return flag ? "max" : "off"
                    }
                    return descriptor?.t3Array("options").first(where: { $0.t3Bool("isDefault") == true })?.t3String("id")
                }()
                let aliases = model.t3Array("aliases")
                    .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                result.append(
                    CodeModelOption(
                        provider: instanceId,
                        id: slug,
                        name: model.t3String("name"),
                        reasoning: hasReasoning,
                        contextWindow: nil,
                        maxTokens: nil,
                        supportsImages: nil,
                        thinkingLevelMap: hasReasoning ? tmap : nil,
                        defaultThinking: defaultThinking,
                        isHidden: model.t3Bool("isCustom") != true && hidden.contains(slug),
                        isDefault: model.t3Bool("isDefault") == true,
                        aliases: aliases.isEmpty ? nil : aliases,
                        optionDescriptors: parsedDescriptors.isEmpty ? nil : parsedDescriptors
                    )
                )
            }
        }
        var catalog = CodeModelCatalog(models: result, favorites: favoriteModels(config: config),
                                       defaultSelection: settings?.field("defaultModelSelection"),
                                       defaultRuntimeMode: settings?.t3String("defaultRuntimeMode"))
        for (id, override) in settings?.t3Object("projectSettingsOverrides") ?? [:] {
            catalog.projectDefaults[id] = override.objectValue?["defaultModelSelection"]
            catalog.projectEngines[id] = override.t3Object("providerInstances").compactMapValues { $0.t3Bool("enabled") }
            if let runtimeMode = override.t3String("defaultRuntimeMode"), !runtimeMode.isEmpty {
                catalog.projectRuntimeModes[id] = runtimeMode
            }
        }
        return catalog
    }

    static func favoritePatch(_ item: CodeFavoriteModel, favorite: Bool) -> CodeJSONValue {
        .object(["setModelFavorites": .array([.object([
            "provider": .string(item.engine), "model": .string(item.modelId), "favorite": .bool(favorite)
        ])])])
    }

    static func autoResumeLimitedThreads(config: CodeJSONValue?) -> Bool {
        config.flatMap(settings)?.t3Bool("autoResumeLimitedThreads") ?? false
    }

    static func autoResumeSettingPatch(_ enabled: Bool) -> CodeJSONValue {
        .object(["autoResumeLimitedThreads": .bool(enabled)])
    }

    static func limitRecoveryCommandPayload(
        commandId: String = UUID().uuidString,
        threadId: String,
        runId: String,
        resetAt: String,
        autoResume: Bool,
        snooze: Bool? = nil
    ) -> CodeJSONValue {
        var recovery: [String: CodeJSONValue] = [
            "runId": .string(runId),
            "resetAt": .string(resetAt),
            "autoResume": .bool(autoResume),
        ]
        if let snooze {
            recovery["snooze"] = .bool(snooze)
        }
        return .object([
            "commandId": .string(commandId),
            "type": .string("thread.metadata.update"),
            "threadId": .string(threadId),
            "limitRecovery": .object(recovery),
        ])
    }

    /// 解析 T3 服务端配置的收藏模型（兼容 settings.favoriteModels 数组/字典、providers[].favoriteModels 与 model.isFavorite）。
    static func favoriteModels(config: CodeJSONValue?) -> [CodeFavoriteModel] {
        guard let config else { return [] }
        let drivers = providerDrivers(config: config)
        var modelNamesByProvider: [String: [String: String]] = [:]
        var providerOrder: [String] = []
        for item in config.t3Array("providers") {
            guard let instanceId = item.t3String("instanceId") else { continue }
            providerOrder.append(instanceId)
            var names: [String: String] = [:]
            for model in item.t3Array("models") {
                if let slug = model.t3String("slug") {
                    names[slug] = model.t3String("name") ?? slug
                }
            }
            modelNamesByProvider[instanceId] = names
        }

        var result: [CodeFavoriteModel] = []
        var seen = Set<String>()

        func appendFavorite(engine rawEngine: String?, model rawModel: String?, explicitName: String? = nil) {
            let trimmedModel = rawModel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmedModel.isEmpty else { return }
            var engine = rawEngine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var slug = trimmedModel
            if engine.isEmpty {
                if let slash = trimmedModel.firstIndex(of: "/") {
                    let candidate = String(trimmedModel[..<slash])
                    let rest = String(trimmedModel[trimmedModel.index(after: slash)...])
                    if modelNamesByProvider[candidate] != nil || !rest.isEmpty {
                        engine = candidate
                        slug = rest
                    }
                } else if let colon = trimmedModel.firstIndex(of: ":") {
                    let candidate = String(trimmedModel[..<colon])
                    let rest = String(trimmedModel[trimmedModel.index(after: colon)...])
                    if modelNamesByProvider[candidate] != nil {
                        engine = candidate
                        slug = rest
                    }
                }
            } else if slug.hasPrefix("\(engine)/"), modelNamesByProvider[engine]?[slug] == nil {
                slug = String(slug.dropFirst(engine.count + 1))
            }
            if engine.isEmpty {
                if let matchedProvider = providerOrder.first(where: { modelNamesByProvider[$0]?[slug] != nil }) {
                    engine = matchedProvider
                }
            }
            guard !engine.isEmpty, !slug.isEmpty else { return }
            let key = "\(engine)/\(slug)"
            guard seen.insert(key).inserted else { return }
            let resolvedName = explicitName ?? modelNamesByProvider[engine]?[slug]
            result.append(
                CodeFavoriteModel(
                    engine: engine,
                    modelId: slug,
                    name: resolvedName,
                    driver: drivers[engine],
                    isFromServer: true
                )
            )
        }

        func parseFavoriteNode(_ node: CodeJSONValue, defaultEngine: String? = nil) {
            switch node {
            case .string(let raw):
                appendFavorite(engine: defaultEngine, model: raw)
            case .array(let list):
                for entry in list {
                    parseFavoriteNode(entry, defaultEngine: defaultEngine)
                }
            case .object(let dict):
                let objEngine = node.t3String("instanceId")
                    ?? node.t3String("providerInstanceId")
                    ?? node.t3String("provider")
                    ?? node.t3String("engine")
                    ?? defaultEngine
                let objModel = node.t3String("model")
                    ?? node.t3String("slug")
                    ?? node.t3String("modelId")
                    ?? node.t3String("modelSlug")
                if let objModel {
                    appendFavorite(engine: objEngine, model: objModel, explicitName: node.t3String("name"))
                } else {
                    for (key, value) in dict.sorted(by: { $0.key < $1.key }) {
                        parseFavoriteNode(value, defaultEngine: key)
                    }
                }
            default:
                break
            }
        }

        let settings = settings(config)
        if let favs = settings?.field("favorites") ?? config.field("favorites") {
            parseFavoriteNode(favs)
            return result // 空数组同样权威，不能用旧字段复活已取消的收藏。
        }
        if let favs = settings?.field("favoriteModels") ?? config.field("favoriteModels") {
            parseFavoriteNode(favs)
        }
        if let providerSettings = settings?.field("providers")?.objectValue {
            for (instanceId, value) in providerSettings.sorted(by: { $0.key < $1.key }) {
                if let favs = value.field("favorites") {
                    parseFavoriteNode(favs, defaultEngine: instanceId)
                }
                if let favs = value.field("favoriteModels") {
                    parseFavoriteNode(favs, defaultEngine: instanceId)
                }
            }
        }
        for item in config.t3Array("providers") {
            guard let instanceId = item.t3String("instanceId") else { continue }
            if let favs = item.field("favorites") {
                parseFavoriteNode(favs, defaultEngine: instanceId)
            }
            if let favs = item.field("favoriteModels") {
                parseFavoriteNode(favs, defaultEngine: instanceId)
            }
            for model in item.t3Array("models") {
                if model.t3Bool("isFavorite") == true || model.t3Bool("favorite") == true,
                   let slug = model.t3String("slug") {
                    appendFavorite(engine: instanceId, model: slug, explicitName: model.t3String("name"))
                }
            }
        }
        return result
    }

    static func commands(config: CodeJSONValue?, provider: String?) -> [CodeSlashCommand] {
        guard let config else { return [] }
        var result: [CodeSlashCommand] = []
        for item in config.t3Array("providers") {
            guard let instanceId = item.t3String("instanceId") else { continue }
            if let provider, !provider.isEmpty, provider != instanceId { continue }
            for command in item.t3Array("slashCommands") {
                guard let name = command.t3String("name") else { continue }
                result.append(CodeSlashCommand(name: name, description: command.t3String("description"), source: instanceId))
            }
            for skill in item.t3Array("skills") {
                guard let name = skill.t3String("name") else { continue }
                result.append(CodeSlashCommand(name: "skill:\(name)", description: skill.t3String("description"), source: "skill"))
            }
        }
        var seen = Set<String>()
        return result.filter { seen.insert($0.id).inserted }
    }

    static func engines(config: CodeJSONValue?) -> [CodeEngineStatus] {
        guard let config else { return [] }
        return config.t3Array("providers").compactMap { item in
            guard let instanceId = item.t3String("instanceId") else { return nil }
            let enabled = (item.t3Bool("enabled") ?? false) && item.t3String("availability") != "unavailable"
            let status = item.t3String("status") ?? ""
            let installed = item.t3Bool("installed") ?? false
            var note = item.t3String("message") ?? ""
            if note.isEmpty {
                note = enabled && status == "ready" ? "已就绪" : (installed ? "未登录或未启用" : "未安装")
            }
            return CodeEngineStatus(
                engine: instanceId,
                label: item.t3String("displayName") ?? instanceId,
                installed: installed,
                ready: enabled && status == "ready",
                version: item.t3String("version"),
                binaryPath: nil,
                note: note,
                driver: item.t3String("driver"),
                availableWhenEnabled: status == "ready" && item.t3String("availability") != "unavailable"
            )
        }
    }

    static func hostStatus(
        config: CodeJSONValue?,
        label: String?,
        threads: [CodeJSONValue],
        ok: Bool
    ) -> CodeHostStatus {
        let lanHost = config?.t3Array("directEndpoints")
            .compactMap { $0.t3String("httpBaseUrl") }
            .compactMap { URL(string: $0)?.host }
            .first
        var running = 0
        var pending = 0
        for row in threads {
            if isRunning(row: row) { running += 1 }
            if row.field("pendingRuntimeRequest") != nil { pending += 1 }
        }
        return CodeHostStatus(
            ok: ok,
            deviceName: label ?? config?.t3String("hostname") ?? "T3",
            lanIp: lanHost,
            tailscale: nil,
            engines: engines(config: config),
            runningSessions: running,
            pendingApprovals: pending
        )
    }

    static func contextUsage(projection: CodeJSONValue?) -> (used: Int?, window: Int?) {
        guard let projection else { return (nil, nil) }
        for turn in projection.t3Array("providerTurns").reversed() {
            guard let usage = turn.field("tokenUsage") else { continue }
            let used = usage.t3Int("usedTokens")
            let window = usage.t3Int("maxTokens")
            if used != nil || window != nil { return (used, window) }
        }
        for thread in projection.t3Array("providerThreads").reversed() {
            guard let usage = thread.field("contextUsage") else { continue }
            let used = usage.t3Int("usedTokens") ?? usage.t3Int("tokens")
            let window = usage.t3Int("maxTokens") ?? usage.t3Int("contextWindow")
            if used != nil || window != nil { return (used, window) }
        }
        return (nil, nil)
    }

    // MARK: - Provider 用量额度（T3 原生 usageLimits）

    /// 从 T3 `config.providers[].usageLimits` 解析出原生额度卡片，使仅连接 T3（无 tbcode）时也能看到各 CLI 额度窗口。
    static func usageLimitAccounts(config: CodeJSONValue?) -> [ProviderAccount] {
        guard let config else { return [] }
        let configuredInstances = settings(config)?.t3Object("providerInstances") ?? [:]
        var accounts: [ProviderAccount] = []
        for provider in config.t3Array("providers") {
            guard let instanceId = provider.t3String("instanceId") else { continue }
            // 已卸载、已停用或不可用的内置提供商（如卸载后的 OpenCode）不再展示在订阅额度中。
            if provider.t3Bool("enabled") == false || provider.t3Bool("installed") == false { continue }
            if provider.t3String("availability") == "unavailable" { continue }
            if configuredInstances[instanceId]?.t3Bool("enabled") == false { continue }
            guard let limits = provider.field("usageLimits") else { continue }
            let driver = provider.t3String("driver")
            let resolved = normalizedUsageProvider(instanceId: instanceId, driver: driver, displayName: provider.t3String("displayName"))
            let aliases = ["claudeagent": "claude", "claude-code": "claude", "claude_code": "claude",
                           "openai-codex": "codex", "muse": "museai", "agy": "antigravity",
                           "opencode-v2": "opencode", "kiro-cli": "kiro", "grokbuild": "grok-build"]
            let custom = (aliases[instanceId.lowercased()] ?? instanceId.lowercased()) != resolved.id
            let suffix = instanceId.replacingOccurrences(of: "%", with: "%25").replacingOccurrences(of: "#", with: "%23")
            let accountID = custom ? resolved.id + "@" + suffix : resolved.id
            let label = provider.t3String("displayName") ?? instanceId
            let windows = parseUsageLimitWindows(limits)
            let unavailable = limits.field("unavailable")
            let needsAccess = limits.t3Bool("needsUsageAccess") == true
            let zeroCap = limits.t3Bool("zeroSpendCap") == true
            guard !windows.isEmpty || unavailable != nil || needsAccess || zeroCap else { continue }
            // 若没有任何窗口数据且 T3 自身已处于未安装/错误/不可用状态，不渲染空白占位项。
            if windows.isEmpty,
               let providerStatus = provider.t3String("status")?.lowercased(),
               ["unavailable", "not_installed", "disabled", "error"].contains(providerStatus) {
                continue
            }
            let status = needsAccess ? "需要在 T3 中允许读取用量" : (zeroCap ? "月度支出上限为 0" : nil)
            let plan = limits.t3String("plan")
                ?? limits.t3String("tier")
                ?? limits.t3String("planType")
                ?? provider.field("auth")?.t3String("plan")
                ?? provider.field("auth")?.t3String("tier")
                ?? ""
            let observedAt = date(limits.t3String("observedAt") ?? limits.t3String("checkedAt") ?? provider.t3String("checkedAt"))
            accounts.append(
                ProviderAccount(
                    id: accountID,
                    name: custom ? resolved.name + " · " + (label == resolved.name ? instanceId : label) : resolved.name,
                    plan: plan,
                    symbol: resolved.symbol,
                    windows: windows,
                    observedAt: observedAt,
                    resetCredits: limits.field("resetCredits")?.t3Int("availableCount"),
                    statusCode: unavailable?.t3String("reason") ?? limits.t3String("statusCode") ?? limits.t3String("status"),
                    statusMessage: status ?? unavailable?.t3String("message") ?? limits.t3String("statusMessage") ?? limits.t3String("message")
                )
            )
        }
        // 额外来源中的账户 ID 可能含个人信息，只将稳定摘要用于卡片和小组件。
        for source in config.t3Array("usageLimitSources") {
            guard let sourceID = source.t3String("id") else { continue }
            let name = source.t3String("label") ?? "T3"
            for key in ["accounts", "quotaAccounts"] {
                for row in source.t3Array(key) {
                    guard let id = row.t3String("id") else { continue }
                    let limits = row.field("usageLimits") ?? row
                    let windows = parseUsageLimitWindows(limits)
                    guard !windows.isEmpty else { continue }
                    let raw = [sourceID, key, id].joined(separator: "\u{0}")
                    let tag = SHA256.hash(data: Data(raw.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
                    let title = row.t3String("label") ?? row.t3String("driver") ?? "账户"
                    accounts.append(ProviderAccount(
                        id: "t3@" + tag, name: name + " · " + title + " " + tag.prefix(4),
                        plan: row.t3String("plan") ?? "", symbol: "gauge.with.dots.needle.67percent",
                        windows: windows, observedAt: date(limits.t3String("checkedAt") ?? source.t3String("checkedAt")),
                        resetCredits: limits.field("resetCredits")?.t3Int("availableCount"),
                        statusMessage: source.t3String("error")
                    ))
                }
            }
        }
        return accounts
    }

    private static func normalizedUsageProvider(instanceId: String, driver: String?, displayName: String?) -> (id: String, name: String, symbol: String) {
        let key = (driver ?? instanceId).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.contains("codex") { return ("codex", "Codex", "terminal") }
        if key.contains("claude") { return ("claude", "Claude", "sparkles") }
        if key.contains("antigravity") || key == "agy" || key.hasPrefix("agy-") { return ("antigravity", "Antigravity", "globe") }
        if key == "cursor" { return ("cursor", "Cursor", "chevron.left.forwardslash.chevron.right") }
        if key.contains("grok-build") || key.contains("grokbuild") { return ("grok-build", "Grok Build", "chevron.left.forwardslash.chevron.right") }
        if key.contains("grok") { return ("grok", "Grok", "bolt") }
        if key.contains("kiro") { return ("kiro", "Kiro", "cpu") }
        if key.contains("muse") { return ("museai", "Muse", "wand.and.stars") }
        if key == "opencode-v2" || key == "opencode" { return ("opencode", "OpenCode", "terminal") }
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (key, (name?.isEmpty == false ? name! : CodeHarnessIconAsset.displayName(engine: instanceId, driver: driver)), "gauge.with.dots.needle.67percent")
    }

    private static func parseUsageLimitWindows(_ limits: CodeJSONValue) -> [QuotaWindow] {
        var result: [QuotaWindow] = []
        let arrayCandidates = limits.t3Array("windows")
            + limits.t3Array("buckets")
            + limits.t3Array("limits")
            + limits.t3Array("items")
        for (index, item) in arrayCandidates.enumerated() {
            if let window = parseUsageLimitWindow(item, fallbackId: "window-\(index)", fallbackTitle: nil, fallbackKind: nil) {
                result.append(window)
            }
        }
        if !result.isEmpty { return result }

        let namedKeys: [(key: String, title: String, kind: String?)] = [
            ("fiveHour", "5 小时额度", "five_hour"),
            ("five_hour", "5 小时额度", "five_hour"),
            ("session", "当前会话", "five_hour"),
            ("primary", "5 小时额度", "five_hour"),
            ("daily", "今日额度", "daily"),
            ("weekly", "本周额度", "weekly"),
            ("secondary", "本周额度", "weekly"),
            ("sevenDay", "本周额度", "weekly"),
            ("seven_day", "本周额度", "weekly"),
            ("monthly", "本月额度", "monthly"),
        ]
        for entry in namedKeys {
            guard let node = limits.field(entry.key) else { continue }
            if let window = parseUsageLimitWindow(node, fallbackId: entry.key, fallbackTitle: entry.title, fallbackKind: entry.kind) {
                result.append(window)
            }
        }
        return result
    }

    private static func parseUsageLimitWindow(
        _ node: CodeJSONValue,
        fallbackId: String,
        fallbackTitle: String?,
        fallbackKind: String?
    ) -> QuotaWindow? {
        guard case .object = node else { return nil }
        let remaining: Double?
        if let raw = node.field("remaining")?.numberValue {
            remaining = raw > 1 ? max(0, min(1, raw / 100)) : max(0, min(1, raw))
        } else if let pct = node.field("remainingPercent")?.numberValue ?? node.field("remaining_percent")?.numberValue {
            remaining = max(0, min(1, pct / 100))
        } else if let pct = node.field("usedPercent")?.numberValue ?? node.field("used_percent")?.numberValue {
            // T3 百分数字段的范围为 0…100，1 代表已用 1%。
            remaining = max(0, min(1, 1 - pct / 100))
        } else if let utilization = node.field("utilization")?.numberValue {
            let frac = utilization > 1 ? utilization / 100 : utilization
            remaining = max(0, min(1, 1 - frac))
        } else if let used = node.field("used")?.numberValue, let limit = node.field("limit")?.numberValue ?? node.field("total")?.numberValue, limit > 0 {
            remaining = max(0, min(1, 1 - used / limit))
        } else {
            remaining = nil
        }
        guard let remaining else { return nil }
        let id = node.t3String("id") ?? node.t3String("key") ?? fallbackId
        let title = node.t3String("title") ?? node.t3String("label") ?? node.t3String("name") ?? fallbackTitle ?? id
        let resetAt = date(node.t3String("resetAt") ?? node.t3String("resetsAt") ?? node.t3String("resets_at"))
            ?? (node.field("resetAtMs")?.numberValue ?? node.field("resetsAtMs")?.numberValue).map { Date(timeIntervalSince1970: $0 / 1000) }
            ?? (node.field("resetAfterSeconds")?.numberValue ?? node.field("resetsInSeconds")?.numberValue).map { Date().addingTimeInterval($0) }
        let resetDesc = node.t3String("resetDescription") ?? node.t3String("resetText") ?? ""
        let kind = node.t3String("kind") ?? node.t3String("window") ?? node.t3String("period") ?? fallbackKind
        return QuotaWindow(
            id: id,
            title: title,
            remaining: remaining,
            resetDescription: resetDesc,
            resetAt: resetAt,
            kind: kind
        )
    }

    // MARK: - Diff

    /// 解析 T3 原生 `review.getDiffPreview` 返回的实时 Git 差异（对齐 T3 `bO` changeType 枚举与双源回退）。
    static func reviewDiffResponse(branch: String?, value: CodeJSONValue, path: String?) -> CodeDiffResponse {
        let sources = value.t3Array("sources")
        func hasChanges(_ source: CodeJSONValue) -> Bool {
            !source.t3Array("files").isEmpty || !(source.t3String("diff") ?? "").isEmpty
        }
        let branchSource = sources.first { $0.t3String("kind") == "branch-range" }
        let workingTreeSource = sources.first { $0.t3String("kind") == "working-tree" }
        let chosen: CodeJSONValue?
        if let branchSource, hasChanges(branchSource) {
            chosen = branchSource
        } else if let workingTreeSource, hasChanges(workingTreeSource) {
            chosen = workingTreeSource
        } else {
            chosen = branchSource ?? workingTreeSource ?? sources.first
        }
        guard let source = chosen else {
            return CodeDiffResponse(
                isGitRepo: true,
                branch: branch,
                totalAdded: 0,
                totalRemoved: 0,
                files: [],
                selectedPath: nil,
                diffText: ""
            )
        }
        let text = source.t3String("diff") ?? ""
        let title = source.t3String("title")
        let baseRef = source.t3String("baseRef")
        let headRef = source.t3String("headRef") ?? branch
        let rawFiles = source.t3Array("files")
        let files: [CodeGitFileChange]
        if !rawFiles.isEmpty {
            files = rawFiles.compactMap { entry in
                guard let filePath = entry.t3String("path"), !filePath.isEmpty else { return nil }
                let status: String
                // 对齐 T3 bO = ["change", "rename-pure", "rename-changed", "new", "deleted"]
                switch (entry.t3String("changeType") ?? "").lowercased() {
                case "new", "added", "untracked": status = "A"
                case "deleted": status = "D"
                case "rename-pure", "rename-changed", "renamed": status = "R"
                default: status = "M"
                }
                return CodeGitFileChange(
                    path: filePath,
                    status: status,
                    added: entry.t3Int("additions") ?? 0,
                    removed: entry.t3Int("deletions") ?? 0
                )
            }
        } else {
            files = diffFiles(text)
        }
        let selected = path.flatMap { wanted in files.first { $0.path == wanted }?.path } ?? files.first?.path
        let diffText = selected.flatMap { chunk(text: text, path: $0) } ?? text
        return CodeDiffResponse(
            isGitRepo: true,
            branch: headRef,
            totalAdded: files.reduce(0) { $0 + $1.added },
            totalRemoved: files.reduce(0) { $0 + $1.removed },
            files: files,
            selectedPath: selected,
            diffText: diffText,
            title: title,
            baseRef: baseRef,
            headRef: headRef
        )
    }

    static func diffResponse(branch: String?, value: CodeJSONValue, path: String?) -> CodeDiffResponse {
        var text = value.t3String("diff") ?? ""
        let repositories = value.t3Array("repositories")
        if text.isEmpty {
            text = repositories
                .compactMap { $0.t3String("diff") }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
        }
        let files = diffFiles(text)
        let selected = path.flatMap { wanted in files.first { $0.path == wanted }?.path } ?? files.first?.path
        let diffText = selected.flatMap { chunk(text: text, path: $0) } ?? text
        return CodeDiffResponse(
            isGitRepo: !text.isEmpty || !repositories.isEmpty,
            branch: branch,
            totalAdded: files.reduce(0) { $0 + $1.added },
            totalRemoved: files.reduce(0) { $0 + $1.removed },
            files: files,
            selectedPath: selected,
            diffText: diffText
        )
    }

    private static func chunks(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var result: [String] = []
        var current: [String] = []
        for line in text.components(separatedBy: "\n") {
            if line.hasPrefix("diff --git ") {
                if !current.isEmpty { result.append(current.joined(separator: "\n")) }
                current = [line]
            } else {
                current.append(line)
            }
        }
        if !current.isEmpty { result.append(current.joined(separator: "\n")) }
        return result
    }

    private static func chunkPath(_ chunk: String) -> String? {
        for line in chunk.components(separatedBy: "\n") {
            if line.hasPrefix("+++ ") {
                let raw = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
                if raw == "/dev/null" { continue }
                return raw.hasPrefix("b/") ? String(raw.dropFirst(2)) : String(raw)
            }
        }
        if let first = chunk.components(separatedBy: "\n").first, first.hasPrefix("diff --git ") {
            let parts = first.dropFirst("diff --git ".count).split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if parts.count == 2 {
                let target = String(parts[1])
                return target.hasPrefix("b/") ? String(target.dropFirst(2)) : target
            }
        }
        return nil
    }

    private static func diffFiles(_ text: String) -> [CodeGitFileChange] {
        chunks(text).compactMap { chunk in
            guard let path = chunkPath(chunk) else { return nil }
            var added = 0
            var removed = 0
            for line in chunk.components(separatedBy: "\n") {
                if line.hasPrefix("+++") || line.hasPrefix("---") { continue }
                if line.hasPrefix("+") { added += 1 }
                if line.hasPrefix("-") { removed += 1 }
            }
            let status: String
            if chunk.contains("new file mode") { status = "A" }
            else if chunk.contains("deleted file mode") { status = "D" }
            else { status = "M" }
            return CodeGitFileChange(path: path, status: status, added: added, removed: removed)
        }
    }

    private static func chunk(text: String, path: String) -> String? {
        chunks(text).first { chunkPath($0) == path }
    }

    // MARK: - 消息队列

    /// 排队中的消息：按 T3 的投递顺序排（queuePosition 优先，其次 ordinal）。
    /// 自动完成 / 通知类消息不是用户写的，不出现在队列里。
    static func queuedRuns(
        runs: [CodeJSONValue],
        messages: [String: CodeJSONValue]
    ) -> [CodeQueuedRun] {
        runs
            .filter { $0.t3String("status") == "queued" }
            .sorted { lhs, rhs in
                let lp = lhs.t3Int("queuePosition") ?? lhs.t3Int("ordinal") ?? Int.max
                let rp = rhs.t3Int("queuePosition") ?? rhs.t3Int("ordinal") ?? Int.max
                if lp != rp { return lp < rp }
                let left = lhs.t3Int("ordinal") ?? 0, right = rhs.t3Int("ordinal") ?? 0
                return left == right ? (lhs.t3String("id") ?? "") < (rhs.t3String("id") ?? "") : left < right
            }
            .compactMap { run in
                guard let id = run.t3String("id"),
                      let message = run.t3String("userMessageId").flatMap({ messages[$0] }),
                      message.field("delegatedCompletion") == nil, message.field("notification") == nil else { return nil }
                let text = message.field("context")?.field("guest")?.t3String("text")
                    ?? message.t3String("text")
                    ?? ""
                let context = message.field("context")
                let references = CodeFileQuote.references(in: text, context: context)
                let plain = references.reduce(text) { $0.replacingOccurrences(of: $1.reference, with: "") }
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return CodeQueuedRun(
                    id: id,
                    text: CodeFileQuote.displayText(text, context: context),
                    requestedAt: run.t3String("requestedAt") ?? message.t3String("createdAt") ?? "",
                    queuePosition: run.t3Int("queuePosition"),
                    isHeld: run.t3Bool("queueHeld") == true,
                    attachmentCount: message.t3Array("attachments").count,
                    editableText: references.isEmpty ? nil : plain
                )
            }
    }
}

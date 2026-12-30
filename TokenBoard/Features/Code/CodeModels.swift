import Foundation

/// 轻量通用 JSON 值，确保工具参数与 SSE data 字段不会因 Int/Bool/Array 类型差异解码失败。
enum CodeJSONValue: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([CodeJSONValue])
    case object([String: CodeJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? container.decode(Int.self) {
            self = .int(i)
        } else if let d = try? container.decode(Double.self) {
            self = .double(d)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else if let a = try? container.decode([CodeJSONValue].self) {
            self = .array(a)
        } else if let o = try? container.decode([String: CodeJSONValue].self) {
            self = .object(o)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var intValue: Int? {
        if case .int(let i) = self { return i }
        return nil
    }

    var objectValue: [String: CodeJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var displayText: String {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "true" : "false"
        case .array(let arr): return arr.map(\.displayText).joined(separator: ", ")
        case .object(let obj):
            return obj.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.displayText)" }.joined(separator: "\n")
        case .null: return ""
        }
    }

    func decode<T: Decodable>(as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

extension CodeJSONValue {
    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var arrayValue: [CodeJSONValue]? {
        if case .array(let items) = self { return items }
        return nil
    }

    var numberValue: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    func field(_ key: String) -> CodeJSONValue? {
        guard case .object(let object) = self, let value = object[key], !value.isNull else { return nil }
        return value
    }

    func t3String(_ key: String) -> String? { field(key)?.stringValue }

    func t3Int(_ key: String) -> Int? {
        guard let value = field(key) else { return nil }
        if let int = value.intValue { return int }
        if let double = value.numberValue { return Int(exactly: double) }
        return nil
    }

    func t3Bool(_ key: String) -> Bool? { field(key)?.boolValue }

    func t3Array(_ key: String) -> [CodeJSONValue] { field(key)?.arrayValue ?? [] }

    func t3Object(_ key: String) -> [String: CodeJSONValue] { field(key)?.objectValue ?? [:] }
}

/// The v2 model contract accepts both a list of {id,value} and a legacy map.
enum T3ModelWire {
    static func options(in selection: CodeJSONValue?) -> [CodeJSONValue] {
        guard let options = selection?.field("options") else { return [] }
        func validValue(_ value: CodeJSONValue?) -> Bool {
            value?.boolValue != nil || value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        if let list = options.arrayValue {
            return list.filter { $0.t3String("id")?.isEmpty == false && validValue($0.field("value")) }
        }
        return (options.objectValue ?? [:]).sorted { $0.key < $1.key }.compactMap { id, value in
            guard !id.isEmpty, validValue(value) else { return nil }
            return .object(["id": .string(id), "value": value])
        }
    }

    static func reasoningOptionID(_ id: String) -> Bool {
        let key = id.lowercased().filter { $0.isLetter }
        return ["thinking", "reasoning", "effort", "reasoningeffort", "thinkinglevel"].contains(key)
    }

    static func canonicalReasoning(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty else { return nil }
        switch raw {
        case "off", "none", "disabled", "false": return "off"
        case "minimal", "low": return "low"
        case "medium", "default": return "medium"
        case "high": return "high"
        case "xhigh", "extra_high", "very_high", "max", "ultrathink", "true": return "max"
        default: return raw
        }
    }

    static func replaceReasoning(
        requested: String?, descriptor: CodeJSONValue?, options: [CodeJSONValue]
    ) -> [CodeJSONValue]? {
        guard let requested else { return options } // nil means do not edit
        let key = descriptor?.t3String("id")
        let matches: (CodeJSONValue) -> Bool = { option in
            guard let id = option.t3String("id") else { return false }
            return key.map { $0 == id } ?? reasoningOptionID(id)
        }
        var output = options.filter { !matches($0) }
        guard !requested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return output }
        guard let descriptor, let key, let canonical = canonicalReasoning(requested) else { return nil }
        let value: CodeJSONValue
        switch descriptor.t3String("type") {
        case "boolean":
            guard canonical == "off" || canonical == "max" else { return nil }
            value = .bool(canonical == "max")
        case "select", nil:
            let allowed = descriptor.t3Array("options").compactMap { $0.t3String("id") }
            guard let chosen = allowed.first(where: { $0 == requested }) ??
                options.first(where: matches)?.t3String("value").flatMap({
                    allowed.contains($0) && canonicalReasoning($0) == canonical ? $0 : nil
                }) ??
                allowed.first(where: { canonicalReasoning($0) == canonical }) else { return nil }
            value = .string(chosen)
        default:
            return nil
        }
        output.append(.object(["id": .string(key), "value": value]))
        return output
    }

    static func replaceOption(
        id: String, value: CodeJSONValue?, descriptor: CodeJSONValue?, options: [CodeJSONValue]
    ) -> [CodeJSONValue]? {
        var output = options.filter { $0.t3String("id") != id }
        guard let value, value != .null else { return output }
        guard let descriptor else { return nil }
        switch descriptor.t3String("type") {
        case "boolean":
            guard let flag = value.boolValue else { return nil }
            output.append(.object(["id": .string(id), "value": .bool(flag)]))
            return output
        case "select", nil:
            guard let text = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return output
            }
            let allowed = descriptor.t3Array("options").compactMap { $0.t3String("id") }
            guard allowed.isEmpty || allowed.contains(text) else { return nil }
            output.append(.object(["id": .string(id), "value": .string(text)]))
            return output
        default:
            return nil
        }
    }

    static func resolve(engine: String, model: String?, availableInstances: Set<String>,
                        modelIsSlug: Bool = false) -> (instanceID: String, slug: String?) {
        guard let model, !model.isEmpty else { return (engine, nil) }
        if !modelIsSlug, let separator = model.firstIndex(of: "/") {
            let instance = String(model[..<separator])
            if availableInstances.contains(instance) {
                return (instance, String(model[model.index(after: separator)...]))
            }
        }
        return (engine, model)
    }
}

struct CodeAppliedThreadConfiguration: Sendable {
    var instanceID: String?
    var model: String?
    var thinkingLevel: String?
    var modelOptions: [String: CodeJSONValue]? = nil
    var title: String?
}

enum CodeHarness: String, CaseIterable, Identifiable {
    case all, pi, codex, antigravity, grok

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "全部"
        case .pi: "Pi"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        case .grok: "Grok"
        }
    }
}

struct CodeEngineStatus: Codable, Identifiable, Hashable, Sendable {
    let engine: String
    let label: String
    let installed: Bool
    let ready: Bool
    let version: String?
    let binaryPath: String?
    let note: String
    var driver: String? = nil

    var availableWhenEnabled: Bool? = nil
    var id: String { engine }
}

enum CodeHarnessIconAsset {
    /// 按 driver（优先）或实例 ID 匹配 T3 支持的全部单色 CLI 图标资源。
    static func assetName(engine: String, driver: String? = nil) -> String? {
        for raw in [driver, engine].compactMap({ $0 }) {
            if let matched = match(raw) { return matched }
        }
        return nil
    }

    static func displayName(engine: String, driver: String? = nil) -> String {
        for raw in [driver, engine].compactMap({ $0 }) {
            let key = normalized(raw)
            if key == "codex" || key.hasPrefix("codex") { return "Codex" }
            if key.contains("claude") { return "Claude" }
            if key.contains("antigravity") || key == "agy" || key.hasPrefix("agy-") { return "Antigravity" }
            if key == "cursor" || key.contains("grok-build") || key.contains("grokbuild") { return "Grok Build" }
            if key.contains("grok") { return "Grok" }
            if key.contains("opencode") { return "OpenCode" }
            if key.contains("kiro") { return "Kiro" }
            if key.contains("muse") { return "Muse Code" }
            if key == "fx" || key.hasPrefix("fx-") || key.hasPrefix("fx_") { return "fx" }
            if key == "pi" || key.hasPrefix("pi-") || key.hasPrefix("pi_") || key.hasSuffix("-pi") { return "Pi" }
            if key.contains("acp") { return "ACP" }
        }
        return engine.uppercased()
    }

    private static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func match(_ raw: String) -> String? {
        let key = normalized(raw)
        guard !key.isEmpty else { return nil }
        switch key {
        case "codex": return "CodeHarnessCodex"
        case "claudeagent", "claude", "claude-code", "claude_code": return "CodeHarnessClaude"
        case "antigravity", "agy": return "CodeHarnessAntigravity"
        case "pi": return "CodeHarnessPi"
        case "cursor", "grok-build", "grokbuild": return "CodeHarnessCursor"
        case "grok": return "CodeHarnessGrok"
        case "opencode", "opencode-v2": return "CodeHarnessOpenCode"
        case "kiro", "kiro-cli": return "CodeHarnessKiro"
        case "muse": return "CodeHarnessMuse"
        case "fx": return "CodeHarnessFx"
        case "acpregistry", "acp": return "CodeHarnessACP"
        default: break
        }
        // 多实例或带后缀的自定义 instanceId（如 codex-work、claude-personal）
        if key.contains("codex") { return "CodeHarnessCodex" }
        if key.contains("claude") { return "CodeHarnessClaude" }
        if key.contains("antigravity") || key.hasPrefix("agy-") || key.hasPrefix("agy_") { return "CodeHarnessAntigravity" }
        if key.contains("grok-build") || key.contains("grokbuild") || key.contains("cursor") { return "CodeHarnessCursor" }
        if key.contains("grok") { return "CodeHarnessGrok" }
        if key.contains("opencode") { return "CodeHarnessOpenCode" }
        if key.contains("kiro") { return "CodeHarnessKiro" }
        if key.contains("muse") { return "CodeHarnessMuse" }
        if key.hasPrefix("fx-") || key.hasPrefix("fx_") { return "CodeHarnessFx" }
        if key.hasPrefix("pi-") || key.hasPrefix("pi_") || key.hasSuffix("-pi") { return "CodeHarnessPi" }
        if key.contains("acp") { return "CodeHarnessACP" }
        return nil
    }
}

struct CodeTailscaleInfo: Codable, Hashable, Sendable {
    let installed: Bool
    let online: Bool
    let dnsName: String?
    let ip: String?
    let serveHttps: Bool?
    let suggestedUrl: String?
}

struct CodeHostStatus: Codable, Hashable, Sendable {
    let ok: Bool
    let deviceName: String
    let lanIp: String?
    let tailscale: CodeTailscaleInfo?
    let engines: [CodeEngineStatus]
    let runningSessions: Int
    let pendingApprovals: Int
}

struct CodeWorkspaceRecent: Codable, Identifiable, Hashable, Sendable {
    let cwd: String
    let name: String
    let sessionCount: Int
    let lastUpdatedAt: String
    let gitBranch: String?
    let exists: Bool

    var id: String { cwd }
}

struct CodeDirectoryEntry: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let path: String

    var id: String { path }
}

struct CodeWorkspaceBrowseNode: Codable, Hashable, Sendable {
    let path: String
    let parentPath: String?
    let directories: [CodeDirectoryEntry]
}

struct CodeWorkspacesResponse: Codable, Sendable {
    let recent: [CodeWorkspaceRecent]
    let browse: CodeWorkspaceBrowseNode
}

struct CodeLimitRecovery: Codable, Hashable, Sendable {
    let runId: String
    let resetAt: String
    var autoResume: Bool
    var snooze: Bool? = nil
    var requestId: String? = nil
}

struct CodeSessionSummary: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var engine: String
    let cwd: String
    let projectName: String
    var title: String
    let createdAt: String
    var updatedAt: String
    var messageCount: Int
    var model: String?
    var thinkingLevel: String?
    /// 非思考类的模型选项值（如 Codex `serviceTier`/`cyberAccessProgram`、Claude `ultracode`/`contextWindow`）。
    var modelOptions: [String: CodeJSONValue]? = nil
    var running: Bool
    var awaitingApproval: Bool
    var activeClients: Int
    var clientKinds: [String]
    var gitBranch: String?
    var gitAdded: Int
    var gitRemoved: Int
    var sessionPath: String?
    var preview: String
    var contextTokens: Int? = nil
    var contextWindow: Int? = nil
    var archived: Bool? = nil
    var readOnly: Bool? = nil
    var engineLabel: String? = nil
    var engineDriver: String? = nil
    var pinnedAt: String? = nil
    var snoozedUntil: String? = nil
    var settled: Bool? = nil
    var unread: Bool? = nil
    var runtimeMode: String? = nil
    var interactionMode: String? = nil
    var projectId: String? = nil
    /// 列表行状态，取值照 T3 的 resolveThreadListStatus：working/preparing/waiting/failed/limited/approval/input/request/ready。
    var listStatus: String? = nil
    var lastError: String? = nil
    /// T3 的置顶顺序键，置顶组按它排，不按时间。
    var pinOrderKey: String? = nil
    /// 运行开始时间，用来在行尾走计时，和 T3 一致。
    var activityStartedAt: String? = nil
    /// T3 原生 lineage.parentThreadId（当 relationshipToParent == "fork" 时有值）。
    var forkParentId: String? = nil
    /// 挂载在该会话下的子代理总数与运行中数量。
    var subagentCount: Int? = nil
    var runningSubagentCount: Int? = nil
    /// 当自身为子代理线程时，指向所属父会话 ID。
    var subagentParentId: String? = nil
    /// 最近一轮 runId，供限额恢复等元数据命令使用。
    var latestRunId: String? = nil
    /// T3 错误分类（如 "usage_limit"）。
    var lastErrorClass: String? = nil
    /// 触发额度限制后的预计重置时间（ISO8601）。
    var usageLimitResetAt: String? = nil
    /// T3 限额恢复配置（重置后自动继续 / 稍后处理）。
    var limitRecovery: CodeLimitRecovery? = nil

    var isSubagent: Bool {
        if let subagentParentId, !subagentParentId.isEmpty { return true }
        return false
    }

    var totalSubagentCount: Int {
        max(0, subagentCount ?? 0)
    }

    var activeSubagentCount: Int {
        max(0, runningSubagentCount ?? 0)
    }

    var isRateLimited: Bool {
        listStatus == "limited" || lastErrorClass == "usage_limit"
    }

    var isAutoResumeScheduled: Bool {
        limitRecovery?.autoResume == true
    }

    var effectiveLimitResetAt: String? {
        if let reset = limitRecovery?.resetAt, !reset.isEmpty { return reset }
        if let reset = usageLimitResetAt, !reset.isEmpty { return reset }
        return nil
    }

    var engineDisplayName: String {
        if let engineLabel, !engineLabel.isEmpty { return engineLabel }
        return CodeHarnessIconAsset.displayName(engine: engine, driver: engineDriver)
    }

    var shortModelLabel: String {
        guard let model, !model.isEmpty else { return "默认模型" }
        if let slash = model.lastIndex(of: "/") {
            return String(model[model.index(after: slash)...])
        }
        return model
    }
}

struct CodeToolDiff: Codable, Hashable, Sendable {
    let path: String
    let added: Int
    let removed: Int
    let text: String
    let truncated: Bool?
}

struct CodeToolOutputImage: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var attachmentId: String? = nil
    var path: String? = nil
    var mimeType: String? = nil
    var dataBase64: String? = nil
    var label: String? = nil
}

/// Older cached Code records predate the server's opt-in omission marker.
@propertyWrapper
struct CodeDefaultFalse: Codable, Hashable, Sendable {
    var wrappedValue: Bool

    init(wrappedValue: Bool) { self.wrappedValue = wrappedValue }

    init(from decoder: Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode(Bool.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    fileprivate func decode(_ type: CodeDefaultFalse.Type, forKey key: Key) throws -> CodeDefaultFalse {
        try decodeIfPresent(type, forKey: key) ?? .init(wrappedValue: false)
    }
}

struct CodeToolCall: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var kind: String
    var summary: String
    var arguments: [String: CodeJSONValue]?
    var output: String
    var isError: Bool
    var status: String
    var durationMs: Double?
    var diff: CodeToolDiff?
    @CodeDefaultFalse var isContentOmitted = false
    var outputImages: [CodeToolOutputImage]? = nil
    var childThreadId: String? = nil
    var childThreadTitle: String? = nil
}

struct CodeTimelineAttachment: Codable, Hashable, Sendable {
    let kind: String
    let name: String
    let mimeType: String
    var id: String? = nil
    var sizeBytes: Int? = nil
}

enum CodeAttachmentUploadState: Equatable, Sendable {
    case idle
    case uploading
    case uploaded
    case failed(String)

    var isUploaded: Bool {
        if case .uploaded = self { return true }
        return false
    }

    var isUploading: Bool {
        if case .uploading = self { return true }
        return false
    }

    var failureMessage: String? {
        if case .failed(let msg) = self { return msg }
        return nil
    }
}

struct CodeAttachmentUpload: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: String
    let name: String
    let mimeType: String
    let dataBase64: String
    var previewData: Data? = nil
    static var mediaDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("TokenBoardDraftMedia", isDirectory: true)
    }
    var localFileURL: URL? = nil
    var uploadedAttachmentId: String? = nil
    var uploadedSizeBytes: Int? = nil
    var uploadState: CodeAttachmentUploadState = .idle

    var isVideo: Bool {
        mimeType.lowercased().hasPrefix("video/")
    }

    init(
        id: UUID = UUID(),
        kind: String,
        name: String,
        mimeType: String,
        dataBase64: String,
        previewData: Data? = nil,
        localFileURL: URL? = nil,
        uploadedAttachmentId: String? = nil,
        uploadedSizeBytes: Int? = nil,
        uploadState: CodeAttachmentUploadState = .idle
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.previewData = previewData
        self.localFileURL = localFileURL
        self.uploadedAttachmentId = uploadedAttachmentId
        self.uploadedSizeBytes = uploadedSizeBytes
        self.uploadState = uploadedAttachmentId != nil ? .uploaded : uploadState
    }

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case name
        case mimeType
        case dataBase64
        case localFileURL
        case previewData
        case uploadedAttachmentId
        case uploadedSizeBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        kind = try c.decode(String.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        mimeType = try c.decode(String.self, forKey: .mimeType)
        dataBase64 = try c.decode(String.self, forKey: .dataBase64)
        let savedURL = try c.decodeIfPresent(URL.self, forKey: .localFileURL)
        // 更新安装后沙盒路径可能变化，只重定位应用自己保存的媒体。
        if let savedURL, savedURL.deletingLastPathComponent().lastPathComponent == "TokenBoardDraftMedia" {
            localFileURL = Self.mediaDirectory.appendingPathComponent(savedURL.lastPathComponent)
        } else {
            localFileURL = savedURL
        }
        uploadedAttachmentId = try c.decodeIfPresent(String.self, forKey: .uploadedAttachmentId)
        uploadedSizeBytes = try c.decodeIfPresent(Int.self, forKey: .uploadedSizeBytes)
        previewData = try c.decodeIfPresent(Data.self, forKey: .previewData)
        uploadState = uploadedAttachmentId != nil ? .uploaded : .idle
    }
}

struct CodeHTMLRenderHeightSample: Codable, Hashable, Sendable {
    let width: Int
    let height: Int
}

/// T3 `html_render` 工具产出的内嵌网页附件。
struct CodeHTMLRender: Codable, Hashable, Sendable {
    let attachmentId: String
    var title: String? = nil
    var height: Int? = nil
    var heights: [CodeHTMLRenderHeightSample]? = nil

    var displayTitle: String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "HTML 预览" : trimmed
    }

    var fileName: String {
        let base = displayTitle
        return base.lowercased().hasSuffix(".html") ? base : "\(base).html"
    }

    func estimatedHeight(forWidth width: Double) -> Double {
        let targetWidth = Int(width.rounded())
        if let samples = heights, !samples.isEmpty {
            let sorted = samples.sorted { $0.width < $1.width }
            if let exact = sorted.first(where: { $0.width >= targetWidth }) {
                return Double(max(140, exact.height))
            }
            if let last = sorted.last {
                return Double(max(140, last.height))
            }
        }
        if let height, height > 0 {
            return Double(max(140, height))
        }
        return 360
    }
}

/// T3 MCP App（`t3McpApp`）工具返回的嵌入式交互视图。
struct CodeMcpAppRender: Codable, Hashable, Sendable {
    let resourceUri: String
    var server: String? = nil
    var toolName: String? = nil
    var title: String? = nil
    var height: Int? = nil
    var toolInputJSON: String? = nil
    var toolOutputJSON: String? = nil

    var displayTitle: String {
        let t = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !t.isEmpty { return t }
        if let toolName, !toolName.isEmpty { return toolName }
        return "MCP 应用"
    }
}

/// T3 `t3_widget_set` 工具关联的首页小组件。
struct CodeHomeWidgetRef: Codable, Hashable, Sendable {
    let widgetId: String
    var title: String? = nil
}

/// T3 `todo_list` 单条任务步骤（保留 pending / running / completed 三态）。
struct CodeTodoStep: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var text: String
    var status: String
}

/// T3 `secret_request` 表单字段。
struct CodeSecretRequestField: Codable, Identifiable, Hashable, Sendable {
    let name: String
    var label: String
    var placeholder: String? = nil
    var isSecret: Bool = true
    var isOptional: Bool = false

    var id: String { name }
}

/// T3 `secret_request` 敏感凭据请求卡。
struct CodeSecretRequestInfo: Codable, Hashable, Sendable {
    var label: String
    var reason: String
    var url: String? = nil
    var placeholder: String? = nil
    var delivery: String? = nil
    var fields: [CodeSecretRequestField]? = nil
    var status: String
}

/// T3 `feedback_request` 代理反馈上报请求卡。
struct CodeFeedbackRequestInfo: Codable, Hashable, Sendable {
    var kind: String
    var subject: String
    var expected: String
    var actual: String
    var workaround: String
    var hasConversationTrace: Bool = false
    var status: String
}

/// T3 `link_request` 跨机关联请求卡。
struct CodeLinkRequestInfo: Codable, Hashable, Sendable {
    var url: String? = nil
    var reason: String
    var environmentId: String? = nil
    var label: String? = nil
    var hint: String? = nil
    var requestedAccess: String? = nil
    var status: String
    var linkedLabel: String? = nil
    var failure: String? = nil
    var runId: String? = nil
    var nodeId: String? = nil
}

/// T3 `handoff_request` 跨机移交请求卡。
struct CodeHandoffRequestInfo: Codable, Hashable, Sendable {
    var environmentId: String? = nil
    var label: String? = nil
    var projectId: String? = nil
    var continuationPrompt: String? = nil
    var status: String
    var acceptedLabel: String? = nil
    var runId: String? = nil
    var nodeId: String? = nil
}

struct CodeAnsweredQA: Codable, Hashable, Sendable, Identifiable {
    let question: String
    let answer: String
    var id: String { question + "|" + answer }
}

/// T3 线程级/结构化事件卡（通知、新建子线程、分叉、移交、计划状态、已回答提问、已处理审批、检查点）。
struct CodeThreadEventInfo: Codable, Hashable, Sendable {
    let eventKind: String
    var title: String? = nil
    var summary: String? = nil
    var detail: String? = nil
    var outcome: String? = nil
    var targetThreadId: String? = nil
    var targetModel: String? = nil
    var strategy: String? = nil
    var planId: String? = nil
    var planStatus: String? = nil
    var fileCount: Int? = nil
    var additions: Int? = nil
    var deletions: Int? = nil
    var files: [String]? = nil
    var filesOmitted: Bool? = nil
    var answeredPairs: [CodeAnsweredQA]? = nil
}

/// T3 `error` 条目结构化重试与验证链接信息。
struct CodeErrorDetail: Codable, Hashable, Sendable {
    var failureClass: String? = nil
    var verificationUrl: String? = nil
    var retryAttempt: Int? = nil
    var retryMaxAttempts: Int? = nil
    var retryDelayMs: Int? = nil
}

/// T3 `system_notice` 里的 MCP 登录提示。
struct CodeMcpSignInNotice: Codable, Hashable, Sendable {
    let server: String
    var requested: Bool = false
}

/// T3 `t3-context://v1/<kind>/<id>` 上下文引用记录。
struct CodeContextRecord: Codable, Identifiable, Hashable, Sendable {
    let contextId: String
    let kind: String
    let label: String
    var filePath: String? = nil
    var rangeLabel: String? = nil
    var attachmentId: String? = nil
    var threadId: String? = nil
    var snippet: String? = nil

    var id: String { "\(kind):\(contextId)" }

    static func extract(from context: CodeJSONValue?) -> [CodeContextRecord] {
        guard let records = context?.t3Array("records"), !records.isEmpty else { return [] }
        return records.prefix(200).compactMap { rec in
            guard let contextId = rec.t3String("contextId"),
                  let kind = rec.t3String("kind") else { return nil }
            let label = rec.t3String("label")
                ?? rec.t3String("title")
                ?? rec.t3String("fileName")
                ?? rec.t3String("filePath")
                ?? kind
            let snippet = rec.t3String("diff")
                ?? rec.t3String("text")
                ?? rec.t3String("excerpt")
                ?? rec.t3String("output")
            return CodeContextRecord(
                contextId: contextId,
                kind: kind,
                label: label,
                filePath: rec.t3String("filePath") ?? rec.t3String("path"),
                rangeLabel: rec.t3String("rangeLabel"),
                attachmentId: rec.t3String("attachmentId") ?? rec.field("attachment")?.t3String("id"),
                threadId: rec.t3String("threadId"),
                snippet: snippet
            )
        }
    }
}

/// MCP `mode: "form"` elicitation 的动态表单字段。
struct CodeMcpFormField: Codable, Identifiable, Hashable, Sendable {
    let name: String
    var title: String
    var detail: String? = nil
    var fieldType: String
    var required: Bool = false
    var enumValues: [String]? = nil
    var enumNames: [String]? = nil
    var defaultValue: String? = nil

    var id: String { name }
}

struct CodeTimelineItem: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var role: String
    var text: String
    var thinking: String
    var model: String?
    var durationMs: Double?
    var tokensBefore: Int?
    var sourceClient: String
    var timestamp: String
    var toolCall: CodeToolCall?
    var attachments: [CodeTimelineAttachment]? = nil
    var htmlRender: CodeHTMLRender? = nil
    /// 所属 run，用于把同一条消息的重复投递合并成一个气泡。
    var runId: String? = nil
    var itemKind: String? = nil
    var phase: String? = nil
    var delivery: String? = nil
    var scheduledTaskId: String? = nil
    var automationTitle: String? = nil
    var isAutomation: Bool? = nil
    var isAgentMessage: Bool? = nil
    var senderThreadId: String? = nil
    var senderThreadTitle: String? = nil
    var ordinal: Int? = nil
    /// Stable v2 message identity: a raw message and its turn item represent the same input.
    var originMessageID: String? = nil
    @CodeDefaultFalse var isContentOmitted = false
    var viewedImages: [CodeToolOutputImage]? = nil
    var mcpApp: CodeMcpAppRender? = nil
    var homeWidget: CodeHomeWidgetRef? = nil
    var todoSteps: [CodeTodoStep]? = nil
    var secretRequest: CodeSecretRequestInfo? = nil
    var feedbackRequest: CodeFeedbackRequestInfo? = nil
    var linkRequest: CodeLinkRequestInfo? = nil
    var handoffRequest: CodeHandoffRequestInfo? = nil
    var threadEvent: CodeThreadEventInfo? = nil
    var errorDetail: CodeErrorDetail? = nil
    var mcpSignIn: CodeMcpSignInNotice? = nil
    var compactionSummary: String? = nil
    var contextRecords: [CodeContextRecord]? = nil
}

extension CodeTimelineItem {
    var isTodoListItem: Bool { itemKind == "todo_list" }
    var isCommentaryItem: Bool { phase == "commentary" }
    var isFinalAnswerItem: Bool { phase == "final_answer" }
    var isAutomationMessage: Bool { isAutomation == true || scheduledTaskId != nil }
    var isCrossThreadAgentMessage: Bool { !isAutomationMessage && (isAgentMessage == true || senderThreadId != nil) }
    var hasAttachments: Bool { !(attachments?.isEmpty ?? true) }
    var hasAlwaysVisibleCard: Bool {
        htmlRender != nil
            || mcpApp != nil
            || homeWidget != nil
            || secretRequest != nil
            || feedbackRequest != nil
            || linkRequest != nil
            || handoffRequest != nil
            || threadEvent != nil
            || itemKind == "sent_message"
            || itemKind == "preview_recording"
    }

    private static let bodyWhitespace = CharacterSet.whitespacesAndNewlines

    var hasVisibleText: Bool {
        text.unicodeScalars.contains { !Self.bodyWhitespace.contains($0) }
    }

    /// 是否适合作为对话流主文案或会话摘要（排除 todo_list 与 commentary 过程播报）。
    var isPrimaryAssistantText: Bool {
        role == "assistant" && (hasAttachments || hasVisibleText) && !isTodoListItem && !isCommentaryItem
    }

    private struct ResponseSegment {
        struct Choice {
            let id: String
            let offset: Int
        }

        // IDs are kept to reproduce the same result even if a projected feed
        // briefly contains repeated IDs across different runs.
        var ids: [String] = []
        var lastNonCommentary: Choice?
        var lastSynchronous: Choice?

        mutating func add(_ item: CodeTimelineItem, offset: Int) {
            ids.append(item.id)
            guard !item.isCommentaryItem else { return }
            let choice = Choice(id: item.id, offset: offset)
            lastNonCommentary = choice
            if item.delivery != "async" { lastSynchronous = choice }
        }
    }

    /// 计算一轮回复中应在主对话流展示的助手消息 ID；其余中间播报与任务清单折叠进思考过程。
    static func visibleResponseItemIDs(in items: [CodeTimelineItem], isRunning: Bool) -> Set<String> {
        var visible = Set<String>()
        var segmentKeys: [String] = []
        var segments: [String: ResponseSegment] = [:]
        var lastCandidateID: String?
        var latestToolOffset = -1

        for (offset, item) in items.enumerated() {
            if isRunning, item.toolCall != nil || item.role == "tool" { latestToolOffset = offset }
            if item.hasAlwaysVisibleCard {
                visible.insert(item.id)
                continue
            }
            guard item.role == "assistant", !item.isTodoListItem,
                  item.hasAttachments || item.hasVisibleText else { continue }
            lastCandidateID = item.id
            if item.isFinalAnswerItem || item.itemKind == "proposed_plan" || item.hasAttachments {
                visible.insert(item.id)
            }
            let key = item.runId ?? "__default__"
            if segments[key] == nil {
                segmentKeys.append(key)
                segments[key] = ResponseSegment()
            }
            segments[key]?.add(item, offset: offset)
        }

        for key in segmentKeys {
            guard let segment = segments[key],
                  !segment.ids.contains(where: visible.contains),
                  let chosen = segment.lastSynchronous ?? segment.lastNonCommentary else { continue }
            // A later tool suppresses this running draft. Scan once for the
            // last tool, not once per run across the rest of a long response.
            if latestToolOffset > chosen.offset { continue }
            visible.insert(chosen.id)
        }

        if !isRunning, visible.isEmpty, let lastCandidateID { visible.insert(lastCandidateID) }
        return visible
    }

    /// 过滤长按预览条目，仅保留用户消息与最终助手答复。
    static func visiblePreviewMessages(in items: [CodeTimelineItem]) -> [CodeTimelineItem] {
        var result: [CodeTimelineItem] = []
        var pendingRun: [CodeTimelineItem] = []

        func flushRun() {
            guard !pendingRun.isEmpty else { return }
            let visibleIDs = visibleResponseItemIDs(in: pendingRun, isRunning: false)
            for item in pendingRun where visibleIDs.contains(item.id) {
                result.append(item)
            }
            pendingRun.removeAll(keepingCapacity: true)
        }

        for item in items {
            if item.role == "assistant" || item.role == "tool" {
                pendingRun.append(item)
            } else {
                flushRun()
                if item.role == "user", item.hasVisibleText {
                    result.append(item)
                }
            }
        }
        flushRun()
        return result
    }
}

/// 预计算的时间线分组：把工具调用、折叠过程与总耗时在数据变化时一次算好，避免滑动/打字期间重复计算。
struct CodeTimelineGroup: Identifiable, Equatable, Sendable {
    let id: String
    var items: [CodeTimelineItem]
    let isResponse: Bool
    let tools: [CodeToolCall]
    let visibleCompletedIDs: Set<String>
    let hasFoldedProcessCompleted: Bool
    let elapsedLabel: String?

    static func build(from timeline: [CodeTimelineItem]) -> [CodeTimelineGroup] {
        var groups: [CodeTimelineGroup] = []
        var response: [CodeTimelineItem] = []
        for item in timeline {
            if isResponseItem(item) {
                response.append(item)
                continue
            }
            if let group = summarize(response) { groups.append(group) }
            response.removeAll(keepingCapacity: true)
            if let group = summarize([item]) { groups.append(group) }
        }
        if let group = summarize(response) { groups.append(group) }
        return groups
    }

    static func isResponseItem(_ item: CodeTimelineItem) -> Bool {
        item.role == "assistant" || item.role == "tool"
    }

    static func summarize(_ items: [CodeTimelineItem]) -> CodeTimelineGroup? {
        guard let first = items.first else { return nil }
        let isResponse = first.role == "assistant" || first.role == "tool"
        guard isResponse else {
            return CodeTimelineGroup(
                id: first.id,
                items: items,
                isResponse: false,
                tools: [],
                visibleCompletedIDs: [],
                hasFoldedProcessCompleted: false,
                elapsedLabel: nil
            )
        }
        let tools = items.compactMap(\.toolCall)
        let visibleIDs = CodeTimelineItem.visibleResponseItemIDs(in: items, isRunning: false)
        let hasFolded = items.contains { item in
            !item.thinking.isEmpty || (
                item.role == "assistant"
                    && item.hasVisibleText
                    && !visibleIDs.contains(item.id)
            )
        }
        return CodeTimelineGroup(
            id: first.id,
            items: items,
            isResponse: true,
            tools: tools,
            visibleCompletedIDs: visibleIDs,
            hasFoldedProcessCompleted: hasFolded,
            elapsedLabel: computeElapsedLabel(for: items)
        )
    }

    static func computeElapsedLabel(for items: [CodeTimelineItem]) -> String? {
        var earliest: Date?
        var latest: Date?
        var fallbackSumMs: Double = 0
        for item in items {
            if let dur = item.durationMs, dur.isFinite, dur > 0 {
                fallbackSumMs += dur
            }
            guard !item.timestamp.isEmpty, let start = ClaudeDateParser.parse(item.timestamp) else { continue }
            if earliest == nil || start < earliest! { earliest = start }
            let end = start.addingTimeInterval(max(0, (item.durationMs ?? 0) / 1000))
            if latest == nil || end > latest! { latest = end }
        }
        let spanSeconds: Double? = if let earliest, let latest, latest > earliest {
            latest.timeIntervalSince(earliest)
        } else if fallbackSumMs > 0 {
            fallbackSumMs / 1000
        } else {
            nil
        }
        guard let spanSeconds, spanSeconds.isFinite, spanSeconds > 0 else { return nil }
        if spanSeconds >= 60 {
            let totalSeconds = Int(spanSeconds.rounded())
            let mins = totalSeconds / 60
            let secs = totalSeconds % 60
            return secs > 0 ? "\(mins) 分 \(secs) 秒" : "\(mins) 分钟"
        }
        return "\(spanSeconds.formatted(.number.precision(.fractionLength(0...1)))) 秒"
    }
}

/// Maps active timeline offsets to presentation groups. Small live mutations
/// should not regroup, reparse, and reformat unrelated historical turns.
struct CodeTimelineGroupIndex: Sendable {
    private var starts: [Int] = []
    private var offsetsByID: [String: Int] = [:]
    private var offsetsByMessageID: [String: Int] = [:]

    init(groups: [CodeTimelineGroup] = []) {
        var offset = 0
        for group in groups {
            starts.append(offset)
            for item in group.items {
                offsetsByID[item.id] = offset
                if item.role == "user", let id = item.originMessageID { offsetsByMessageID[id] = offset }
                offset += 1
            }
        }
    }

    func offset(for id: String) -> Int? { offsetsByID[id] }
    func offset(forMessageID id: String) -> Int? { offsetsByMessageID[id] }

    mutating func append(_ item: CodeTimelineItem, at offset: Int, groups: inout [CodeTimelineGroup]) {
        offsetsByID[item.id] = offset
        if item.role == "user", let id = item.originMessageID { offsetsByMessageID[id] = offset }
        if CodeTimelineGroup.isResponseItem(item),
           let last = groups.indices.last, groups[last].isResponse {
            var rows = groups[last].items
            rows.append(item)
            groups[last] = CodeTimelineGroup.summarize(rows)!
        } else {
            starts.append(offset)
            groups.append(CodeTimelineGroup.summarize([item])!)
        }
    }

    mutating func replace(_ item: CodeTimelineItem, at offset: Int, groups: inout [CodeTimelineGroup]) -> Bool {
        // Last group start <= item offset.
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if starts[mid] <= offset { lo = mid + 1 } else { hi = mid }
        }
        let group = lo - 1
        guard groups.indices.contains(group),
              groups[group].isResponse == CodeTimelineGroup.isResponseItem(item) else { return false }
        let index = offset - starts[group]
        guard groups[group].items.indices.contains(index) else { return false }
        let old = groups[group].items[index]
        if old.id != item.id {
            if offsetsByID[old.id] == offset { offsetsByID[old.id] = nil }
            offsetsByID[item.id] = offset
        }
        if old.role == "user", let id = old.originMessageID,
           old.originMessageID != item.originMessageID || item.role != "user",
           offsetsByMessageID[id] == offset { offsetsByMessageID[id] = nil }
        if item.role == "user", let id = item.originMessageID { offsetsByMessageID[id] = offset }
        if Self.sameSummaryInputs(old, item) {
            groups[group].items[index] = item
        } else {
            var rows = groups[group].items
            rows[index] = item
            groups[group] = CodeTimelineGroup.summarize(rows)!
        }
        return true
    }

    static func sameSummaryInputs(_ a: CodeTimelineItem, _ b: CodeTimelineItem) -> Bool {
        // The actual item is still replaced, including card bodies and
        // references. Only inputs to tools, visibility, folding and elapsed
        // time can invalidate the summary of the full group.
        a.id == b.id && a.role == b.role && a.itemKind == b.itemKind &&
        a.phase == b.phase && a.delivery == b.delivery && a.runId == b.runId &&
        a.timestamp == b.timestamp && a.durationMs == b.durationMs && a.toolCall == b.toolCall &&
        a.hasAttachments == b.hasAttachments && a.hasAlwaysVisibleCard == b.hasAlwaysVisibleCard &&
        a.thinking.isEmpty == b.thinking.isEmpty && a.hasVisibleText == b.hasVisibleText
    }
}

struct CodeApprovalRequest: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let sessionId: String
    let method: String
    let title: String
    let message: String
    let options: [String]
    let placeholder: String
    let prefill: String
    let createdAt: String
    /// 智能体在问用户问题（区别于工具审批）；有值时界面改用提问卡片。
    var questions: [CodeQuestion]? = nil
    var optionWarnings: [String: String]? = nil
    /// MCP `mode: "form"` elicitation 表单字段定义。
    var mcpFormFields: [CodeMcpFormField]? = nil
    /// MCP `mode: "url"` elicitation 外部链接。
    var elicitationUrl: String? = nil
    var elicitationMode: String? = nil
}

struct CodeQuestionOption: Codable, Hashable, Sendable, Identifiable {
    let label: String
    let detail: String
    let value: String
    var preview: String? = nil

    var id: String { value + "|" + label }
}

struct CodeQuestion: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let header: String
    let prompt: String
    let options: [CodeQuestionOption]
    let multiSelect: Bool
    let minSelections: Int
    let allowCustomAnswer: Bool
    let required: Bool
    let initialAnswer: String
}

struct CodeSlashCommand: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let description: String?
    let source: String?

    var id: String { "\(source ?? "cmd"):\(name)" }
}

/// 排队中的消息：当前有回复在跑时，用户先发出去、等这轮结束后再执行。
struct CodeQueuedRun: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let text: String
    let requestedAt: String
    let queuePosition: Int?
    let isHeld: Bool
    let attachmentCount: Int
    var editableText: String? = nil
}

enum T3QueueChange: Sendable {
    case edit(id: String, text: String)
    case cancel(id: String)
    case promote(id: String)
    case start(id: String)
    case move(id: String, up: Bool)
    case resume

    var runID: String? {
        switch self {
        case .edit(let id, _), .cancel(let id), .promote(let id), .start(let id), .move(let id, _): id
        case .resume: nil
        }
    }

    static func destination(_ id: String, up: Bool, queue: [String]) -> CodeJSONValue? {
        guard let index = queue.firstIndex(of: id) else { return nil }
        if up { return index > 0 ? .string(queue[index - 1]) : nil }
        guard index + 1 < queue.count else { return nil }
        return index + 2 < queue.count ? .string(queue[index + 2]) : .null
    }

    static func hidesQueuedInput(_ raw: CodeJSONValue, run: CodeJSONValue?, isTurnItem: Bool) -> Bool {
        let user = isTurnItem ? raw.t3String("type") == "user_message" : raw.t3String("role") == "user"
        guard user else { return false }
        let status = run?.t3String("status")
        if status == "queued" { return true }
        if status == "cancelled" {
            if isTurnItem { return raw.t3String("inputIntent") == "queued_turn" }
            return run?.t3String("startedAt") == nil
        }
        return false
    }
}

/// Shared by shell mapping and pure bulk eligibility; independent of UI and provider metadata.
enum T3ShellRuntime {
    private static let activeStatuses: Set<String> = ["preparing", "starting", "running"]

    /// 对齐 T3 `nOt` + `gR` + `jI`：从原始 Shell 行 `OE` 派生有效运行时状态（无 active/latestRun 且无待等后台任务时返回 nil）。
    static func effectiveStatus(row: CodeJSONValue) -> String? {
        if let explicit = row.field("runtime")?.t3String("status") {
            return explicit
        }
        let status = row.t3String("status") ?? "idle"
        let bgTasks = row.t3Array("pendingBackgroundTasks")
        let hasAwaitedBg = bgTasks.contains { task in
            if task.t3Bool("awaited") == true { return true }
            let kind = task.t3String("kind") ?? ""
            return kind == "subagent" || kind == "background_task"
        }
        let isWaitingBg = hasAwaitedBg && status != "failed"
        let activityRunStatus = row.t3String("activityRunStatus")
        if row.t3String("latestRunId") == nil && !isWaitingBg && activityRunStatus == nil {
            return nil
        }
        return isWaitingBg ? "idle" : (activityRunStatus ?? status)
    }

    /// 对齐 T3 `eOt` / `pR(gR(row))`：运行态需结合 `activityRunStatus` 与 `blockedOnThreadWait`，并在等待审批时让位给审批态。
    static func isRunning(row: CodeJSONValue) -> Bool {
        if row.field("pendingRuntimeRequest") != nil { return false }
        if row.t3Bool("blockedOnThreadWait") == true { return false }
        if let runtimeStatus = effectiveStatus(row: row) {
            if activeStatuses.contains(runtimeStatus) || runtimeStatus == "queued" { return true }
            if runtimeStatus == "waiting" { return row.t3String("activeRunId") != nil }
        }
        return false
    }
}

/// Reversible T3 list actions only. Batch mode never stops a live run or deletes a thread.
enum CodeBulkTriage: Sendable {
    case settle
    case unsettle
    case snooze(Date)
    case unsnooze
    case markUnread

    static let selectionLimit = 24

    var needsIdleProjection: Bool {
        switch self { case .settle, .snooze: true; default: false }
    }

    static func safeIdleProjection(_ response: CodeJSONValue) -> Bool {
        let projection = response.field("projection") ?? response
        guard let runs = projection.field("runs")?.arrayValue else { return false }
        let busy = Set(["queued", "preparing", "starting", "running", "waiting"])
        return !runs.contains { busy.contains($0.t3String("status") ?? "") }
            && !projection.t3Array("runtimeRequests").contains { $0.t3String("status") == "pending" }
    }

    func payload(for row: CodeJSONValue, id: String, now: Date, commandID: UUID = UUID()) -> CodeJSONValue? {
        guard row.t3String("id") == id, row.t3String("archivedAt") == nil,
              row.t3String("deletedAt") == nil, row.t3Bool("readOnly") != true else { return nil }
        // 对齐 T3 原始 Shell 行 OE：检查 pendingRuntimeRequest、activeRunId、activityRunStatus、blockedOnThreadWait 与 runningSubagentCount。
        let status = row.t3String("activityRunStatus") ?? row.t3String("status") ?? ""
        let waitingForInput = row.field("pendingRuntimeRequest") != nil
        let busy = waitingForInput
            || T3ShellRuntime.isRunning(row: row)
            || row.t3String("activeRunId") != nil
            || row.t3Bool("blockedOnThreadWait") == true
            || (row.t3Int("runningSubagentCount") ?? 0) > 0
            || ["working", "queued", "preparing", "starting", "running", "waiting"].contains(status)
        let settled = row.t3String("settledOverride").map { $0 == "settled" } ?? (row.t3String("settledAt") != nil)
        let snoozed = row.t3String("snoozedUntil").flatMap { ClaudeDateParser.parse($0) }.map { $0 > now } ?? false
        var fields: [String: CodeJSONValue] = ["commandId": .string(commandID.uuidString), "threadId": .string(id)]
        switch self {
        case .settle:
            guard !settled, !busy, row.field("group") == nil, row.t3Array("pendingBackgroundTasks").isEmpty else { return nil }
            fields["type"] = .string("thread.settle")
        case .unsettle:
            guard settled, !busy, row.field("group") == nil else { return nil }
            fields["type"] = .string("thread.unsettle")
            fields["reason"] = .string("user")
        case .snooze(let until):
            guard !busy, !settled, until > now, row.field("group") == nil,
                  row.t3Array("pendingBackgroundTasks").isEmpty else { return nil }
            fields["type"] = .string("thread.snooze")
            fields["snoozedUntil"] = .string(ISO8601DateFormatter().string(from: until))
        case .unsnooze:
            guard snoozed, !busy, row.field("group") == nil else { return nil }
            fields["type"] = .string("thread.unsnooze")
            fields["reason"] = .string("user")
        case .markUnread:
            guard !busy, row.t3Bool("latestRunQuiet") != true,
                  row.t3String("latestRunCompletedAt") != nil else { return nil }
            fields["type"] = .string("thread.mark-unread")
        }
        return .object(fields)
    }
}

struct CodeBulkTriageResult: Sendable {
    var confirmed = 0
    var skipped = 0
    var rejected = 0
    var unconfirmed = 0
    var unattempted = 0
}

enum CodePendingSubmissionStatus: Codable, Equatable, Sendable {
    case waitingForConnection
    case uploadingAttachments
    case sending
    case failed(String)

    var label: String {
        switch self {
        case .waitingForConnection: return "等待连接恢复后自动发送"
        case .uploadingAttachments: return "正在补传附件…"
        case .sending: return "正在发送…"
        case .failed(let message): return message.isEmpty ? "发送失败 · 点击重试" : "发送失败：\(message)"
        }
    }

    var isBusy: Bool {
        switch self {
        case .uploadingAttachments, .sending: return true
        case .waitingForConnection, .failed: return false
        }
    }
}

/// An immutable, user-selected workspace excerpt. The source is never read
/// again, and the wire payload never contains the absolute workspace path.
struct CodeFileQuote: Codable, Identifiable, Hashable, Sendable {
    let id: UUID
    let filePath: String
    let firstLine: Int
    let lastLine: Int
    let excerpt: String

    static let limitPerMessage = 5
    static let sourceByteLimit = 1_048_576
    static let excerptUTF16Limit = 32_000

    static func select(relativePath: String, source: String, range: NSRange) -> Self? {
        guard source.utf8.count <= sourceByteLimit else { return nil }
        let original = source as NSString
        guard range.location != NSNotFound, range.location >= 0, range.length > 0,
              range.location < original.length, range.length <= original.length - range.location else { return nil }
        let first = original.lineRange(for: NSRange(location: range.location, length: 0))
        let last = original.lineRange(for: NSRange(location: range.location + range.length - 1, length: 0))
        let length = NSMaxRange(last) - first.location
        guard length > 0, length <= excerptUTF16Limit + 2 else { return nil }
        var excerpt = original.substring(with: NSRange(location: first.location, length: length))
        if excerpt.last?.isNewline == true { excerpt.removeLast() }
        let firstLine = original.substring(to: first.location).reduce(1) { $0 + ($1.isNewline ? 1 : 0) }
        let lastLine = excerpt.reduce(firstLine) { $0 + ($1.isNewline ? 1 : 0) }
        let quote = Self(id: UUID(), filePath: relativePath, firstLine: firstLine, lastLine: lastLine, excerpt: excerpt)
        return quote.isValid ? quote : nil
    }

    var isValid: Bool {
        guard !filePath.isEmpty, !filePath.hasPrefix("/"), filePath.utf16.count <= 2_048,
              !filePath.utf8.contains(0), !filePath.contains(where: \.isNewline),
              !filePath.split(separator: "/").contains(".."), !filePath.split(separator: "/").contains("."),
              firstLine > 0, lastLine >= firstLine, lastLine < Int.max, lastLine - firstLine < 500,
              !excerpt.isEmpty, excerpt.utf16.count <= Self.excerptUTF16Limit else { return false }
        return excerpt.filter(\.isNewline).count == lastLine - firstLine
    }

    var lineLabel: String { firstLine == lastLine ? "L\(firstLine)" : "L\(firstLine) to L\(lastLine)" }

    var label: String {
        let name = filePath.split(separator: "/").last.map(String.init) ?? "File"
        let cleaned = String(name.prefix(64).map { ["[", "]", "<", ">", "\\"].contains($0) || $0.isNewline ? " " : $0 })
        let safeName = cleaned.utf16.count > 150 ? "File" : cleaned
        return "\(safeName) \(lineLabel)"
    }

    var contextID: String { id.uuidString.lowercased() }
    var reference: String { "[\(label)](t3-context://v1/review-comment/\(contextID))" }

    var record: CodeJSONValue {
        let ext = (filePath as NSString).pathExtension.lowercased().prefix(24)
        let language = !ext.isEmpty && ext.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
            ? String(ext) : "text"
        return .object([
            "version": .int(1), "contextId": .string(contextID), "kind": .string("review-comment"),
            "label": .string(label), "sectionId": .string("file:" + filePath), "sectionTitle": .string("File excerpt"),
            "filePath": .string(filePath), "startIndex": .int(firstLine - 1), "endIndex": .int(lastLine - 1),
            "rangeLabel": .string(lineLabel), "text": .string(""), "diff": .string(excerpt),
            "fenceLanguage": .string(language),
        ])
    }

    static func references(in text: String, context: CodeJSONValue?) -> [(reference: String, label: String)] {
        (context?.t3Array("records") ?? []).prefix(200).compactMap { record in
            guard record.t3String("kind") == "review-comment",
                  record.t3String("sectionId")?.hasPrefix("file:") == true,
                  let id = record.t3String("contextId"), id.count <= 128,
                  let label = record.t3String("label"), label.count <= 200 else { return nil }
            let reference = "[\(label)](t3-context://v1/review-comment/\(id))"
            return text.contains(reference) ? (reference, label) : nil
        }
    }

    static func displayText(_ text: String, context: CodeJSONValue?) -> String {
        references(in: text, context: context).reduce(text) {
            $0.replacingOccurrences(of: $1.reference, with: "文件摘录：\($1.label)")
        }
    }
}

/// 离线 / 未连接 / 附件尚未上传完成时的本地待发件箱条目，连上 T3 后自动补发。
struct CodePendingSubmission: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let sessionID: String
    var text: String
    var mode: String
    var attachments: [CodeAttachmentUpload]
    var fileQuotes: [CodeFileQuote]? = nil
    var status: CodePendingSubmissionStatus
    let createdAt: Date
    // Optional for decoding pre-idempotency queues. Never replay those automatically.
    var deliveryProtocol: Int?

    init(
        id: UUID = UUID(),
        sessionID: String,
        text: String,
        mode: String,
        attachments: [CodeAttachmentUpload] = [],
        fileQuotes: [CodeFileQuote] = [],
        status: CodePendingSubmissionStatus = .waitingForConnection,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sessionID = sessionID
        self.text = text
        self.mode = mode
        self.attachments = attachments
        self.fileQuotes = fileQuotes.isEmpty ? nil : fileQuotes
        self.status = status
        self.createdAt = createdAt
        self.deliveryProtocol = 1
    }

    mutating func restoreForDelivery() {
        if deliveryProtocol != 1 {
            status = .failed("旧版待发消息，请先确认 T3 是否已经收到，再手动重试。")
        } else if status.isBusy {
            status = .waitingForConnection
        }
    }
}

/// 提示词暂存箱（Prompt Stash）：把写到一半的长提示词暂存起来，稍后一键恢复或复用。
struct CodeStashedPrompt: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let sessionID: String?
    let text: String
    let createdAt: Date

    init(id: UUID = UUID(), sessionID: String?, text: String, createdAt: Date = Date()) {
        self.id = id
        self.sessionID = sessionID
        self.text = text
        self.createdAt = createdAt
    }
}

struct CodeModelOptionChoice: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    var isDefault: Bool? = nil
}

struct CodeModelOptionDescriptor: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let type: String
    var role: String? = nil
    var options: [CodeModelOptionChoice]? = nil
    var currentValue: CodeJSONValue? = nil

    var isReasoning: Bool {
        role == "reasoning" || T3ModelWire.reasoningOptionID(id)
    }
}

enum CodeThinkingDisplay {
    static func label(id: String, serverLabel: String? = nil) -> String {
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "off", "none", "disabled", "false": return "关闭"
        case "minimal": return "极低"
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh", "extra_high", "very_high": return "超高"
        case "max": return "最大"
        case "ultra": return "Ultra"
        case "ultrathink": return "Ultrathink"
        case "persistent": return "Persistent"
        case "true": return "开启"
        default:
            let clean = serverLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return clean.isEmpty ? id : clean
        }
    }
}

struct CodeModelOption: Codable, Identifiable, Hashable, Sendable {
    let provider: String?
    let id: String
    let name: String?
    let reasoning: Bool?
    var contextWindow: Int? = nil
    var maxTokens: Int? = nil
    var supportsImages: Bool? = nil
    var thinkingLevelMap: [String: String?]? = nil
    var defaultThinking: String? = nil
    var isHidden = false
    var isDefault = false
    var aliases: [String]? = nil
    var optionDescriptors: [CodeModelOptionDescriptor]? = nil

    var fullId: String {
        if let provider, !provider.isEmpty {
            return "\(provider)/\(id)"
        }
        return id
    }

    func matchesModelID(_ candidate: String) -> Bool {
        if fullId == candidate || id == candidate { return true }
        if let aliases, aliases.contains(candidate) { return true }
        if let provider, !provider.isEmpty, candidate.hasPrefix("\(provider)/") {
            let suffix = String(candidate.dropFirst(provider.count + 1))
            if id == suffix || (aliases?.contains(suffix) == true) { return true }
        }
        return false
    }

    var reasoningDescriptor: CodeModelOptionDescriptor? {
        guard let descriptors = optionDescriptors, !descriptors.isEmpty else { return nil }
        return descriptors.first(where: { $0.role == "reasoning" }) ?? descriptors.first(where: \.isReasoning)
    }

    var extraOptionDescriptors: [CodeModelOptionDescriptor] {
        (optionDescriptors ?? []).filter {
            !$0.isReasoning && ($0.type == "boolean" || !($0.options ?? []).isEmpty)
        }
    }

    var reasoningChoices: [CodeModelOptionChoice] {
        if let descriptor = reasoningDescriptor {
            if descriptor.type == "boolean" {
                return [
                    CodeModelOptionChoice(id: "off", label: "关闭"),
                    CodeModelOptionChoice(id: "max", label: "开启"),
                ]
            }
            if let opts = descriptor.options, !opts.isEmpty {
                return opts
            }
        }
        return CodeThinkingLevel.supportedCases(for: self).map { level in
            let resolved = level.resolvedForModel(self) ?? level.rawValue
            return CodeModelOptionChoice(id: resolved, label: level.title)
        }
    }

    func resolvedReasoningOptionID(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        let choices = reasoningChoices
        guard !choices.isEmpty else { return nil }
        if let exact = choices.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
            return exact.id
        }
        if let canonical = T3ModelWire.canonicalReasoning(raw),
           let matched = choices.first(where: { T3ModelWire.canonicalReasoning($0.id) == canonical }) {
            return matched.id
        }
        return nil
    }

    func reasoningDisplayLabel(for raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        if let exact = reasoningChoices.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) {
            return CodeThinkingDisplay.label(id: exact.id, serverLabel: exact.label)
        }
        if let canonical = T3ModelWire.canonicalReasoning(raw),
           let matched = reasoningChoices.first(where: { T3ModelWire.canonicalReasoning($0.id) == canonical }) {
            return CodeThinkingDisplay.label(id: matched.id, serverLabel: matched.label)
        }
        return CodeThinkingDisplay.label(id: raw, serverLabel: nil)
    }

    var displayName: String {
        let base = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (base?.isEmpty == false ? base! : id)
    }

    var summaryDescription: String {
        if id.lowercased().contains("opus") {
            return "旗舰推理模型，擅长跨模块架构设计与疑难排错"
        }
        if id.lowercased().contains("sonnet") {
            return "均衡主力模型，兼顾编码准确度与响应速度"
        }
        if id.lowercased().contains("haiku") || id.lowercased().contains("flash") {
            return "轻量高速模型，适合快速编辑、检索与日常问答"
        }
        if id.lowercased().contains("codex") || id.lowercased().contains("gpt") {
            return "高并发代码模型，适合长链路修改与自动化验证"
        }
        return reasoning == true ? "支持深度推理与工具协同" : "通用快速响应模型"
    }
}

enum CodeThinkingLevel: String, CaseIterable, Identifiable, Sendable {
    case off
    case low
    case medium
    case high
    case max

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: "关闭"
        case .low: "低"
        case .medium: "中"
        case .high: "高"
        case .max: "最大"
        }
    }

    var dotCount: Int {
        switch self {
        case .off: 0
        case .low: 1
        case .medium: 2
        case .high: 3
        case .max: 4
        }
    }

    static func optionalFromServer(_ raw: String?) -> CodeThinkingLevel? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none", "disabled", "false": return .off
        case "minimal", "low": return .low
        case "medium", "default": return .medium
        case "high": return .high
        case "xhigh", "extra_high", "very_high", "max", "ultrathink", "true": return .max
        default: return nil
        }
    }

    static func fromServer(_ raw: String?) -> CodeThinkingLevel {
        optionalFromServer(raw) ?? .low
    }

    static func supportedCases(for model: CodeModelOption?) -> [CodeThinkingLevel] {
        guard let model, model.reasoning != false else { return [] }
        if let tmap = model.thinkingLevelMap, !tmap.isEmpty {
            return Self.allCases.filter { level in
                if level == .max {
                    return (tmap["max"] ?? nil) != nil || (tmap["xhigh"] ?? nil) != nil
                }
                return (tmap[level.rawValue] ?? nil) != nil
            }
        }
        return model.reasoning == true ? Self.allCases : []
    }

    func resolvedForModel(_ model: CodeModelOption?) -> String? {
        let supported = Self.supportedCases(for: model)
        guard !supported.isEmpty else { return nil }
        guard let tmap = model?.thinkingLevelMap, !tmap.isEmpty else {
            return rawValue
        }
        if self == .max, (tmap["max"] ?? nil) == nil, (tmap["xhigh"] ?? nil) != nil {
            return "xhigh"
        }
        if (tmap[rawValue] ?? nil) != nil {
            return rawValue
        }
        if self == .max, (tmap["high"] ?? nil) != nil { return "high" }
        if self == .medium, (tmap["low"] ?? nil) != nil { return "low" }
        guard let fallback = supported.first else { return nil }
        if fallback == .max, (tmap["max"] ?? nil) == nil, (tmap["xhigh"] ?? nil) != nil {
            return "xhigh"
        }
        return fallback.rawValue
    }
}

/// T3 或本地收藏的模型条目，对应「CLI + 模型」。
struct CodeFavoriteModel: Codable, Identifiable, Hashable, Sendable {
    let engine: String
    let modelId: String
    var name: String? = nil
    var driver: String? = nil
    var isFromServer: Bool = false

    var id: String { "\(engine)/\(modelId)" }
    var fullId: String { "\(engine)/\(modelId)" }

    var displayName: String {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false ? trimmed! : modelId)
    }
}

/// 保留原始收藏及隐藏模型的能力，展示和新建只使用可见项。
struct CodeModelCatalog: Equatable, Sendable {
    let models: [CodeModelOption]
    let favorites: [CodeFavoriteModel]
    var defaultSelection: CodeJSONValue?
    var projectDefaults: [String: CodeJSONValue] = [:]
    var projectEngines: [String: [String: Bool]] = [:]
    var projectRuntimeModes: [String: String] = [:]
    var defaultRuntimeMode: String? = nil

    func readyEngines(_ engines: [CodeEngineStatus], project: String?) -> [CodeEngineStatus] {
        let overrides = project.flatMap { projectEngines[$0] }
        return engines.filter { engine in
            guard let enabled = overrides?[engine.engine] else { return engine.ready }
            return enabled && (engine.availableWhenEnabled ?? engine.ready)
        }
    }

    func runtimeMode(for project: String?) -> String? {
        if let project, let mode = projectRuntimeModes[project], !mode.isEmpty {
            return mode
        }
        return defaultRuntimeMode
    }

    func selection(for project: String?) -> CodeJSONValue? {
        // 项目显式指定 null 表示自动选择，不再继承全局默认。
        let choice = project.flatMap { projectDefaults[$0] } ?? defaultSelection
        guard let choice, let engine = choice.t3String("instanceId"),
              project.flatMap({ projectEngines[$0]?[engine] }) != false,
              let slug = choice.t3String("model"),
              visible(engine).contains(where: { $0.matchesModelID(slug) }) else { return nil }
        return choice
    }

    func visible(_ engine: String?, retaining current: String? = nil) -> [CodeModelOption] {
        models.filter { model in
            (engine == nil || model.provider == engine) &&
            (!model.isHidden || (current.map { model.matchesModelID($0) } ?? false))
        }
    }

    func allHidden(_ engine: String) -> Bool {
        models.contains { $0.provider == engine } && visible(engine).isEmpty
    }

    func preferred(_ engine: String) -> CodeModelOption? {
        let choices = visible(engine)
        return choices.first(where: \.isDefault) ?? choices.first
    }

    func visibleFavorites(_ items: [CodeFavoriteModel], ready: Set<String>) -> [CodeFavoriteModel] {
        let ids = Set(models.lazy.filter { !$0.isHidden }.map(\.fullId))
        return items.filter { ready.contains($0.engine) && ids.contains($0.fullId) }
    }
}

struct CodeModelsListResponse: Codable, Sendable {
    let models: [CodeModelOption]
}

struct CodeSessionResourcesResponse: Codable, Sendable {
    let commands: [CodeSlashCommand]
    let models: [CodeModelOption]
    var runtimeModes: [String] = []
    var interactionModes: [String] = []
}

struct CodeGitFileChange: Codable, Identifiable, Hashable, Sendable {
    let path: String
    let status: String
    let added: Int
    let removed: Int

    var id: String { path }
}

struct CodeGitSummary: Codable, Hashable, Sendable {
    let isGitRepo: Bool
    let branch: String?
    let added: Int?
    let removed: Int?
    let changedFiles: Int?
}

/// 工作区改动量（列表行用）。
struct CodeTreeStats: Hashable, Sendable {
    let added: Int
    let removed: Int
}

struct CodeDiffResponse: Codable, Hashable, Sendable {
    let isGitRepo: Bool
    let branch: String?
    let totalAdded: Int
    let totalRemoved: Int
    let files: [CodeGitFileChange]
    let selectedPath: String?
    let diffText: String
    var title: String? = nil
    var baseRef: String? = nil
    var headRef: String? = nil
}

struct CodeSessionDetailResponse: Codable, Sendable {
    let session: CodeSessionSummary
    let timeline: [CodeTimelineItem]
    let pendingApprovals: [CodeApprovalRequest]
    let commands: [CodeSlashCommand]
    let models: [CodeModelOption]
    let latestSeq: Int
    let git: CodeGitSummary?
    var hasMoreHistory: Bool? = nil
    var historyCursor: String? = nil
    var queuedRuns: [CodeQueuedRun]? = nil
}

// MARK: - Workflow 数据模型

struct CodeWorkflowCounts: Sendable, Equatable {
    var needsYou: Int = 0
    var active: Int = 0
    var total: Int = 0

    var badgeCount: Int {
        needsYou > 0 ? needsYou : active
    }
}

struct CodeWorkflowQuestion: Identifiable, Sendable, Equatable {
    let id: String
    let runId: String
    let name: String
    let title: String
    let prompt: String
    let choices: [String]
    let createdAt: String?
}

struct CodeWorkflowRun: Identifiable, Sendable, Equatable {
    let id: String
    let workflowName: String
    let title: String
    let status: String
    let summary: String?
    let currentStep: String?
    let updatedAt: String?
    let createdAt: String?

    var isActive: Bool {
        ["running", "waiting", "paused"].contains(status.lowercased())
    }

    var needsAttention: Bool {
        ["waiting", "paused"].contains(status.lowercased())
    }

    var canResume: Bool {
        ["paused", "stopped"].contains(status.lowercased())
    }

    var canCancel: Bool {
        ["running", "waiting", "paused"].contains(status.lowercased())
    }

    var statusLabel: String {
        switch status.lowercased() {
        case "running": return "运行中"
        case "waiting": return "等待你"
        case "paused": return "已暂停"
        case "completed": return "已完成"
        case "stopped": return "已中止"
        case "skipped": return "已跳过"
        case "cancelled": return "已取消"
        default: return status.isEmpty ? "未知" : status
        }
    }

}

struct CodeWorkflowStep: Identifiable, Sendable, Equatable {
    let id: String
    let name: String
    let status: String
    let summary: String?
}

struct CodeWorkflowDetail: Sendable, Equatable {
    let run: CodeWorkflowRun
    let steps: [CodeWorkflowStep]
    let questions: [CodeWorkflowQuestion]
}

struct CodeSessionsListResponse: Codable, Sendable {
    let sessions: [CodeSessionSummary]
    let unavailableEngines: [String]?
    var projects: [CodeProject]? = nil
    var subagentsByParent: [String: [CodeSessionSummary]]? = nil
}

/// T3 的项目图标：自选 lucide / emoji / 文字缩写，颜色是调色板 token。
struct CodeProjectIcon: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Hashable, Sendable {
        case lucide, emoji, monogram
    }

    var kind: Kind
    var name: String? = nil
    var text: String? = nil
    var emoji: String? = nil
    var color: String? = nil
}

/// 项目 = Mac 上一个工作目录，会话都挂在项目下。
struct CodeProject: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var workspaceRoot: String
    var pinned: Bool = false
    var sessionCount: Int = 0
    var faviconPath: String? = nil
    var icon: CodeProjectIcon? = nil

    /// 没有归属项目的会话在筛选器里的合成 id。
    static let noProjectFilterID = "__no_project__"

    var isNoProject: Bool {
        if title == "No project" || title == "无项目" { return true }
        let trimmed = workspaceRoot.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return trimmed.hasSuffix(".t3/scratch")
    }

    var displayTitle: String { isNoProject ? "无项目" : title }

    var iconCacheKey: String {
        [
            id,
            faviconPath ?? "",
            icon?.kind.rawValue ?? "",
            icon?.name ?? "",
            icon?.text ?? "",
            icon?.emoji ?? "",
            icon?.color ?? "",
        ].joined(separator: "|")
    }
}

/// Mac 上的定时任务（T3 的 scheduled task）。
struct CodeScheduledTask: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var title: String
    var prompt: String
    var enabled: Bool
    var scheduleText: String
    var definition: CodeJSONValue? = nil
    var nextRunAt: String? = nil
    var lastRunStatus: String? = nil
    var lastRunError: String? = nil
    var runCount: Int = 0
}

struct CodeLiveTimelineSnapshot: Sendable {
    let timeline: [CodeTimelineItem]
    let approvals: [CodeApprovalRequest]
    let queuedRuns: [CodeQueuedRun]
    let hasMoreHistory: Bool
    let session: CodeSessionSummary?
}

struct CodeSSEEvent: Decodable, Sendable {
    let seq: Int?
    let type: String
    let sessionId: String?
    let sourceClient: String?
    let timestamp: String?
    let data: CodeJSONValue?

    // In-process T3 updates already hold native values. Keep legacy SSE wire
    // decoding, but do not reserialize long histories just to deliver locally.
    var timelineItem: CodeTimelineItem? = nil
    var timelineSnapshot: CodeLiveTimelineSnapshot? = nil
    var queuedRuns: [CodeQueuedRun]? = nil

    enum CodingKeys: String, CodingKey {
        case seq, type, sessionId, sourceClient, timestamp, data
    }
}

enum CodeSessionFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部会话"
    case running = "运行中"
    case approval = "待审批"

    var id: String { rawValue }
}

#if DEBUG
enum CodeDemoFixtures {
    static let demoProjects: [CodeProject] = [
        CodeProject(
            id: "demo-project-design", title: "Design", workspaceRoot: "/Users/demo/Projects/Design",
            sessionCount: 1, icon: CodeProjectIcon(kind: .emoji, emoji: "🎨", color: "pink")
        ),
        CodeProject(
            id: "demo-project-tokenboard", title: "TokenBoard-iOS", workspaceRoot: "/Users/demo/Projects/TokenBoard-iOS",
            sessionCount: 2, icon: CodeProjectIcon(kind: .monogram, text: "TB", color: "blue")
        ),
        CodeProject(
            id: "demo-project-agent", title: "AgentConfig", workspaceRoot: "/Users/demo/Projects/AgentConfig",
            sessionCount: 1, icon: CodeProjectIcon(kind: .lucide, name: "terminal", color: "emerald")
        ),
        CodeProject(
            id: "demo-project-none", title: "No project", workspaceRoot: "/Users/tao-xu/.t3/scratch",
            sessionCount: 0, icon: CodeProjectIcon(kind: .lucide, name: "message-square-dashed", color: "gray")
        ),
    ]

    static let demoSessions: [CodeSessionSummary] = [
        CodeSessionSummary(
            id: "demo-antigravity-code", engine: "antigravity", cwd: "/Users/demo/Projects/Design",
            projectName: "Design", title: "整理横向筛选交互", createdAt: "2026-11-23T10:00:00Z",
            updatedAt: "2026-11-23T10:15:00Z", messageCount: 1, model: nil, thinkingLevel: nil,
            running: false, awaitingApproval: false, activeClients: 0, clientKinds: [], gitBranch: nil,
            gitAdded: 0, gitRemoved: 0, sessionPath: nil, preview: "已整理交互。"
        ),
        CodeSessionSummary(
            id: "demo-pi-code-1",
            engine: "pi",
            cwd: "/Users/demo/Projects/TokenBoard-iOS",
            projectName: "TokenBoard-iOS",
            title: "接入 Pi RPC 与层级 B 同步总线",
            createdAt: "2026-11-24T09:10:00Z",
            updatedAt: "2026-11-24T09:28:00Z",
            messageCount: 8,
            model: "workbuddy/deepseek-v4.1-flash",
            thinkingLevel: "high",
            running: true,
            awaitingApproval: true,
            activeClients: 2,
            clientKinds: ["cli", "ios"],
            gitBranch: "main",
            gitAdded: 48,
            gitRemoved: 12,
            sessionPath: nil,
            preview: "确认是否执行 swift test 验证修改",
            contextTokens: 309_000,
            contextWindow: 1_000_000
        ),
        CodeSessionSummary(
            id: "demo-pi-code-2",
            engine: "codex",
            cwd: "/Users/demo/Projects/TokenBoard-iOS",
            projectName: "TokenBoard-iOS",
            title: "用量页面分割线与构成明细统一",
            createdAt: "2026-11-24T07:05:00Z",
            updatedAt: "2026-11-24T08:12:00Z",
            messageCount: 14,
            model: "workbuddy/deepseek-v4.1-flash",
            thinkingLevel: "low",
            running: false,
            awaitingApproval: false,
            activeClients: 0,
            clientKinds: [],
            gitBranch: "main",
            gitAdded: 19,
            gitRemoved: 6,
            sessionPath: nil,
            preview: "已完成 DashboardView 与 UsageView 对齐。"
        ),
        CodeSessionSummary(
            id: "demo-pi-code-3",
            engine: "grok",
            cwd: "/Users/demo/Projects/AgentConfig",
            projectName: "AgentConfig",
            title: "核查四家 CLI 共用 AGENTS 守则软链",
            createdAt: "2026-11-23T14:20:00Z",
            updatedAt: "2026-11-23T15:02:00Z",
            messageCount: 6,
            model: "workbuddy/deepseek-v4.1-flash",
            thinkingLevel: "low",
            running: false,
            awaitingApproval: false,
            activeClients: 0,
            clientKinds: [],
            gitBranch: "master",
            gitAdded: 4,
            gitRemoved: 0,
            sessionPath: nil,
            preview: "已核验 ~/.pi/agent/AGENTS.md 软链生效。"
        ),
    ]

    static let demoHostStatus = CodeHostStatus(
        ok: true,
        deviceName: "Mac mini",
        lanIp: "192.168.1.100",
        tailscale: CodeTailscaleInfo(
            installed: true,
            online: true,
            dnsName: "mac-mini.tailnet.ts.net",
            ip: "100.88.12.9",
            serveHttps: true,
            suggestedUrl: "https://mac-mini.tailnet.ts.net"
        ),
        engines: [
            CodeEngineStatus(engine: "pi", label: "Pi CLI", installed: true, ready: true, version: "1.6.0", binaryPath: "/usr/local/bin/pi", note: "原生 RPC + 会话同步已就绪"),
            CodeEngineStatus(engine: "codex", label: "Codex CLI", installed: true, ready: true, version: "0.172.0", binaryPath: "/opt/homebrew/bin/codex", note: "原生 App-Server"),
            CodeEngineStatus(engine: "antigravity", label: "Antigravity (agy)", installed: true, ready: true, version: "1.5.16", binaryPath: "/usr/local/bin/agy", note: "原生 ACP 协议"),
            CodeEngineStatus(engine: "grok", label: "Grok CLI", installed: true, ready: true, version: "1.0.92", binaryPath: nil, note: "原生 ACP 协议"),
        ],
        runningSessions: 1,
        pendingApprovals: 1
    )

    static var demoTimeline: [CodeTimelineItem] {
        let fmt = ISO8601DateFormatter()
        let t1User = fmt.string(from: Date().addingTimeInterval(-95))
        let t1Read = fmt.string(from: Date().addingTimeInterval(-92))
        let t1Edit = fmt.string(from: Date().addingTimeInterval(-90))
        let t1Asst = fmt.string(from: Date().addingTimeInterval(-88))
        let t2User = fmt.string(from: Date().addingTimeInterval(-6))
        let t2Bash = fmt.string(from: Date().addingTimeInterval(-3))

        return [
            CodeTimelineItem(
                id: "demo-t-1",
                role: "user",
                text: "把 sendBadge 在浅色模式可发送状态改成纯白箭头，并补一段验证示例。",
                thinking: "",
                model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: "cli",
                timestamp: t1User,
                toolCall: nil
            ),
            CodeTimelineItem(
                id: "demo-t-2",
                role: "tool",
                text: "",
                thinking: "",
                model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: "pi",
                timestamp: t1Read,
                toolCall: CodeToolCall(
                    id: "tc-read",
                    name: "read",
                    kind: "read",
                    summary: "TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift",
                    arguments: ["path": .string("TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift"), "offset": .int(205)],
                    output: "207: private var sendBadge: some View {\n216: ClaudeGlyph.up.sized(20).blendMode(.destinationOut)",
                    isError: false,
                    status: "done",
                    durationMs: 24,
                    diff: nil
                )
            ),
            CodeTimelineItem(
                id: "demo-t-3",
                role: "tool",
                text: "",
                thinking: "",
                    model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: "pi",
                timestamp: t1Edit,
                toolCall: CodeToolCall(
                    id: "tc-edit",
                    name: "edit",
                    kind: "edit",
                    summary: "TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift",
                    arguments: ["path": .string("TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift")],
                    output: "已更新 sendBadge：有输入时显示纯白箭头，空输入保留液态玻璃挖空。",
                    isError: false,
                    status: "done",
                    durationMs: 38,
                    diff: CodeToolDiff(
                        path: "TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift",
                        added: 3,
                        removed: 0,
                        text: """
                        --- a/TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift
                        +++ b/TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift
                        @@ -211,6 +211,9 @@
                                         RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                             .fill(ClaudePalette.ink)
                                             .frame(width: 11, height: 11)
                        +            } else if hasText {
                        +                ClaudeGlyph.up.sized(20)
                        +                    .foregroundStyle(Color.white)
                                     } else {
                                         ClaudeGlyph.up.sized(20)
                                             .blendMode(.destinationOut)
                        """,
                        truncated: false
                    )
                )
            ),
            CodeTimelineItem(
                id: "demo-t-4",
                role: "assistant",
                text: """
                已更新 **sendBadge**，有输入时改用 `Color.white` 渲染纯白箭头并保持空态挖空。

                ```swift
                if hasText {
                    ClaudeGlyph.up.sized(20).foregroundStyle(Color.white)
                }
                ```
                """,
                thinking: "比对浅深色主题：可发送态使用 #FFFFFF 箭头配强调色按钮底，空态保持 destinationOut。",
                model: "workbuddy/deepseek-v4.1-flash",
                durationMs: 1850,
                tokensBefore: nil,
                sourceClient: "pi",
                timestamp: t1Asst,
                toolCall: nil
            ),
            CodeTimelineItem(
                id: "demo-t-5-user",
                role: "user",
                text: "继续跑一遍 Xcode 模拟器编译验证。",
                thinking: "",
                model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: "ios",
                timestamp: t2User,
                toolCall: nil
            ),
            CodeTimelineItem(
                id: "demo-t-5",
                role: "tool",
                text: "",
                thinking: "",
                model: nil,
                durationMs: nil,
                tokensBefore: nil,
                sourceClient: "pi",
                timestamp: t2Bash,
                toolCall: CodeToolCall(
                    id: "tc-bash",
                    name: "bash",
                    kind: "bash",
                    summary: "xcodebuild -scheme TokenBoard -sdk iphonesimulator build",
                    arguments: ["command": .string("xcodebuild -scheme TokenBoard -sdk iphonesimulator build")],
                    output: "CompileSwift normal arm64 ClaudeComposerView.swift",
                    isError: false,
                    status: "running",
                    durationMs: nil,
                    diff: nil
                )
            ),
        ]
    }

    static let demoApproval = CodeApprovalRequest(
        id: "demo-req-1",
        sessionId: "demo-pi-code-1",
        method: "confirm",
        title: "扩展请求确认命令执行",
        message: "是否允许运行 `python3 -m unittest discover -s tests` 并将改动同步至本地测试环境？",
        options: [],
        placeholder: "",
        prefill: "",
        createdAt: "2026-11-24T09:12:14Z"
    )

    static let demoCommands: [CodeSlashCommand] = [
        CodeSlashCommand(name: "compact", description: "手动压缩上下文保留摘要", source: "builtin"),
        CodeSlashCommand(name: "skill:code-skeleton", description: "提取代码语法骨架节省探索耗时", source: "skill"),
        CodeSlashCommand(name: "skill:ipa-resign", description: "IPA 侧载重签名工作流", source: "skill"),
    ]

    static let demoModels: [CodeModelOption] = [
        CodeModelOption(
            provider: "antigravity",
            id: "claude-opus-5-5",
            name: "Opus 5.5",
            reasoning: true,
            contextWindow: 1_000_000,
            maxTokens: 128_000,
            supportsImages: true,
            thinkingLevelMap: ["off": "none", "low": "low", "medium": "medium", "high": "high", "max": "max"]
        ),
        CodeModelOption(
            provider: "antigravity",
            id: "claude-sonnet-5-5",
            name: "Sonnet 5.5",
            reasoning: true,
            contextWindow: 1_000_000,
            maxTokens: 64_000,
            supportsImages: true,
            thinkingLevelMap: ["off": "none", "low": "low", "medium": "medium", "high": "high", "max": "max"]
        ),
        CodeModelOption(
            provider: "workbuddy",
            id: "deepseek-v4.1-flash",
            name: "DeepSeek V4.1 Flash",
            reasoning: true,
            contextWindow: 128_000,
            maxTokens: 64_000,
            supportsImages: false,
            thinkingLevelMap: ["off": "none", "low": "low", "medium": nil, "high": "high", "max": "max"]
        ),
        CodeModelOption(
            provider: "openai-codex",
            id: "gpt-5.3-codex",
            name: "GPT-5.3 Codex",
            reasoning: true,
            contextWindow: 400_000,
            maxTokens: 128_000,
            supportsImages: true,
            thinkingLevelMap: ["off": "none", "low": "low", "medium": "medium", "high": "high", "xhigh": "xhigh"]
        ),
    ]

    static let demoFavoriteModels: [CodeFavoriteModel] = [
        CodeFavoriteModel(engine: "antigravity", modelId: "claude-opus-5-5", name: "Opus 5.5", driver: "antigravity", isFromServer: true),
        CodeFavoriteModel(engine: "codex", modelId: "gpt-5.3-codex", name: "GPT-5.3 Codex", driver: "codex", isFromServer: true),
    ]

    static let demoDiff = CodeDiffResponse(
        isGitRepo: true,
        branch: "main",
        totalAdded: 51,
        totalRemoved: 12,
        files: [
            CodeGitFileChange(path: "TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift", status: "M", added: 3, removed: 0),
            CodeGitFileChange(path: "backend/code_service.py", status: "A", added: 48, removed: 0),
            CodeGitFileChange(path: "backend/native_server.py", status: "M", added: 0, removed: 12),
        ],
        selectedPath: "TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift",
        diffText: """
        --- a/TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift
        +++ b/TokenBoard/Features/ClaudeReplica/ClaudeComposerView.swift
        @@ -211,6 +211,9 @@
                         RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                             .fill(ClaudePalette.ink)
                             .frame(width: 11, height: 11)
        +            } else if hasText {
        +                ClaudeGlyph.up.sized(20)
        +                    .foregroundStyle(Color.white)
                     } else {
                         ClaudeGlyph.up.sized(20)
                             .blendMode(.destinationOut)
        """
    )
}
#endif

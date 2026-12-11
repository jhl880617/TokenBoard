import Foundation
import SwiftUI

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

    var id: String { engine }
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

struct CodeSessionSummary: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let engine: String
    let cwd: String
    let projectName: String
    var title: String
    let createdAt: String
    var updatedAt: String
    var messageCount: Int
    var model: String?
    var thinkingLevel: String?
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

    var engineDisplayName: String {
        if let engineLabel, !engineLabel.isEmpty { return engineLabel }
        return switch engine {
        case "pi": "Pi"
        case "codex": "Codex"
        case "antigravity": "AGY"
        case "grok": "Grok"
        default: engine.uppercased()
        }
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
}

struct CodeTimelineAttachment: Codable, Hashable, Sendable {
    let kind: String
    let name: String
    let mimeType: String
    var id: String? = nil
    var sizeBytes: Int? = nil
}

struct CodeAttachmentUpload: Encodable, Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: String
    let name: String
    let mimeType: String
    let dataBase64: String
    var previewData: Data? = nil

    init(
        id: UUID = UUID(),
        kind: String,
        name: String,
        mimeType: String,
        dataBase64: String,
        previewData: Data? = nil
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.mimeType = mimeType
        self.dataBase64 = dataBase64
        self.previewData = previewData
    }

    enum CodingKeys: String, CodingKey {
        case kind
        case name
        case mimeType
        case dataBase64
    }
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
    /// 所属 run，用于把同一条消息的重复投递合并成一个气泡。
    var runId: String? = nil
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
}

struct CodeQuestionOption: Codable, Hashable, Sendable, Identifiable {
    let label: String
    let detail: String
    let value: String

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

    var fullId: String {
        if let provider, !provider.isEmpty {
            return "\(provider)/\(id)"
        }
        return id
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

    static func fromServer(_ raw: String?) -> CodeThinkingLevel {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "off", "none": return .off
        case "minimal", "low": return .low
        case "medium": return .medium
        case "high": return .high
        case "xhigh", "max": return .max
        default: return .low
        }
    }

    static func supportedCases(for model: CodeModelOption?) -> [CodeThinkingLevel] {
        guard let tmap = model?.thinkingLevelMap, !tmap.isEmpty else {
            return Self.allCases
        }
        let filtered = Self.allCases.filter { level in
            if level == .max {
                let supportsMax = (tmap["max"] ?? nil) != nil
                let supportsXHigh = (tmap["xhigh"] ?? nil) != nil
                if tmap.keys.contains("max") || tmap.keys.contains("xhigh") {
                    return supportsMax || supportsXHigh
                }
                return true
            }
            if let entry = tmap[level.rawValue] {
                return entry != nil
            }
            return true
        }
        return filtered.isEmpty ? [.low, .high] : filtered
    }

    func resolvedForModel(_ model: CodeModelOption?) -> String {
        guard let tmap = model?.thinkingLevelMap, !tmap.isEmpty else {
            return rawValue
        }
        if self == .max, (tmap["max"] ?? nil) == nil, (tmap["xhigh"] ?? nil) != nil {
            return "xhigh"
        }
        if let entry = tmap[rawValue] {
            if entry != nil {
                return rawValue
            }
            if self == .max, (tmap["high"] ?? nil) != nil { return "high" }
            if self == .medium, (tmap["low"] ?? nil) != nil { return "low" }
        }
        return rawValue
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

struct CodeDiffResponse: Codable, Hashable, Sendable {
    let isGitRepo: Bool
    let branch: String?
    let totalAdded: Int
    let totalRemoved: Int
    let files: [CodeGitFileChange]
    let selectedPath: String?
    let diffText: String
}

struct CodeSessionDetailResponse: Codable, Sendable {
    let session: CodeSessionSummary
    let timeline: [CodeTimelineItem]
    let pendingApprovals: [CodeApprovalRequest]
    let commands: [CodeSlashCommand]
    let models: [CodeModelOption]
    let latestSeq: Int
    let git: CodeGitSummary?
}

struct CodeSessionsListResponse: Codable, Sendable {
    let sessions: [CodeSessionSummary]
    let unavailableEngines: [String]?
    var projects: [CodeProject]? = nil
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
    var nextRunAt: String? = nil
    var lastRunStatus: String? = nil
    var lastRunError: String? = nil
    var runCount: Int = 0
}

struct CodeSSEEvent: Decodable, Sendable {
    let seq: Int?
    let type: String
    let sessionId: String?
    let sourceClient: String?
    let timestamp: String?
    let data: CodeJSONValue?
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

import Foundation

// 独立编译映射层时不需要引入聊天界面。
enum ClaudeDateParser {
    static func parse(_ value: String) -> Date? { ISO8601DateFormatter().date(from: value) }
}

@main
struct T3ModelPreferencesChecks {
    static func main() throws {
        let json = #"""
        {
          "settings": {
            "defaultModelSelection":{"instanceId":"other","model":"a"},
            "projectSettingsOverrides":{
              "custom":{"defaultModelSelection":{"instanceId":"codex","model":"b","options":[{"id":"reasoningEffort","value":"high"}]},"providerInstances":{"other":{"enabled":false}}},
              "auto":{"defaultModelSelection":null},
              "hidden":{"defaultModelSelection":{"instanceId":"codex","model":"a"}},
              "enabled":{"providerInstances":{"other":{"enabled":true}}}
            },
            "providerModelPreferences": {
              "codex": {"hiddenModels":["a","custom","more"],"modelOrder":["gone","c","c","a"]},
              "other": {"hiddenModels":["b"],"modelOrder":[]}
            },
            "providerInstances":{"codex":{"config":{"customModels":[{"slug":"more","name":"额外模型"}]}}},
            "favorites":[{"provider":"codex","model":"a"},{"provider":"other","model":"a"},{"provider":"codex","model":"c"}],
            "favoriteModels":["codex/b"]
          },
          "providers":[
            {"instanceId":"codex","enabled":true,"status":"ready","models":[
              {"slug":"a","isDefault":true},{"slug":"b","isFavorite":true},{"slug":"c"},
              {"slug":"d"},{"slug":"custom","isCustom":true}]},
            {"instanceId":"other","driver":"codex","enabled":true,"status":"ready","models":[{"slug":"a"},{"slug":"b"}]}
          ]
        }
        """#
        func catalog(_ text: String) throws -> CodeModelCatalog {
            T3Mapping.modelCatalog(config: try JSONDecoder().decode(CodeJSONValue.self, from: Data(text.utf8)))
        }
        let initial = try catalog(json)
        let engines = T3Mapping.engines(config: try JSONDecoder().decode(CodeJSONValue.self, from: Data(json.utf8)))
        precondition(initial.readyEngines(engines, project: nil).count == 2)
        precondition(initial.readyEngines(engines, project: "custom").map(\.engine) == ["codex"])
        let unavailable = json.replacingOccurrences(of: #""driver":"codex""#, with: #""driver":"codex","availability":"unavailable""#)
        let limited = T3Mapping.engines(config: try JSONDecoder().decode(CodeJSONValue.self, from: Data(unavailable.utf8)))
        precondition(initial.readyEngines(limited, project: "enabled").map(\.engine) == ["codex"])
        precondition(initial.selection(for: nil)?.t3String("instanceId") == "other")
        precondition(initial.selection(for: "custom")?.t3Array("options").first?.t3String("value") == "high")
        precondition(initial.selection(for: "auto") == nil && initial.selection(for: "hidden") == nil)
        precondition(initial.visible("codex", retaining: "codex/a").contains { $0.id == "a" })
        precondition(!initial.visible("other", retaining: "codex/b").contains { $0.id == "b" })
        precondition(initial.visible("codex").map(\.id) == ["c","b","d","custom","more"])
        precondition(initial.preferred("codex")?.id == "c")
        precondition(initial.visible("other").map(\.id) == ["a"])
        precondition(initial.favorites.map(\.id) == ["codex/a","other/a","codex/c"])
        let shown = initial.visibleFavorites(initial.favorites, ready: ["other","codex"])
        precondition(shown.map(\.id) == ["other/a","codex/c"])
        let patch = T3Mapping.favoritePatch(shown[0], favorite: false)
        let edits = patch.t3Array("setModelFavorites")
        precondition(edits.count == 1 && edits[0].t3String("provider") == "other")
        precondition(edits[0].t3String("model") == "a" && edits[0].t3Bool("favorite") == false)
        precondition(patch.field("favorites") == nil)
        let changed = try catalog(json.replacingOccurrences(of: #""a","custom","more""#, with: #""c""#))
        precondition(changed.preferred("codex")?.id == "a")
        precondition(changed.visible("codex").first?.id == "a")
        let sparse = try catalog(json.replacingOccurrences(of: #""settings""#, with: #""sparseSettings""#))
        precondition(sparse == initial)
        let empty = try catalog(json.replacingOccurrences(of: #""favorites":["#, with: #""favorites":[],"old":["#)
            .replacingOccurrences(of: #""hiddenModels":["b"]"#, with: #""hiddenModels":["a","b"]"#))
        precondition(empty.favorites.isEmpty && empty.preferred("other") == nil)
        precondition(empty.allHidden("other") && !empty.allHidden("codex"))
        func decode(_ raw: String) throws -> CodeJSONValue {
            try JSONDecoder().decode(CodeJSONValue.self, from: Data(raw.utf8))
        }
        let full = try decode(#"""
        {"providers":[
            {"instanceId":"codex","driver":"codex","models":[{"slug":"a","capabilities":{"optionProfileId":"p0"}}],
             "usageLimits":{"windows":[{"label":"周","usedPercent":100}],"resetCredits":{"availableCount":0}}},
            {"instanceId":"work","driver":"codex","usageLimits":{"windows":[{"usedPercent":1}]}}
        ],"modelCapabilityProfiles":{"p0":[{"id":"reasoningEffort"}]}}
        """#)
        let config = T3Mapping.configuration(full)
        let quotas = T3Mapping.usageLimitAccounts(config: config)
        precondition(quotas.map(\.id) == ["codex","codex@work"])
        precondition(quotas.first?.windows.first?.remaining == 0 && quotas.first?.resetCredits == 0)
        precondition(quotas.last?.windows.first?.remaining == 0.99)
        let delta = try decode(#"{"providers":[{"instanceId":"codex","driver":"codex"}]}"#)
        let changedConfig = T3Mapping.configuration(delta, previous: config, delta: true)
        let providers = changedConfig.t3Array("providers")
        precondition(providers.count == 1)
        precondition(providers[0].t3Array("models").first?.field("capabilities")?.t3Array("optionDescriptors").count == 1)
        precondition(T3Mapping.usageLimitAccounts(config: changedConfig).isEmpty)
        let cleared = T3Mapping.configuration(.object(["providers": .array([])]), previous: config, delta: true)
        precondition(cleared.t3Array("providers").isEmpty)
        precondition(T3Mapping.configuration(delta).t3Array("providers")[0].t3Array("models").isEmpty)
        let extra = try decode(#"""
        {"usageLimitSources":[{"id":"gateway","label":"额度池","quotaAccounts":[
          {"id":"one","label":"甲","windows":[{"usedPercent":60}]},
          {"id":"two","label":"乙","windows":[{"usedPercent":80}]}]}]}
        """#)
        let extras = T3Mapping.usageLimitAccounts(config: extra)
        precondition(extras.count == 2 && extras[0].id != extras[1].id)
        precondition(extras == T3Mapping.usageLimitAccounts(config: extra))
        let request = try decode(#"{"id":"r","kind":"permission","status":"pending"}"#)
        let approval = try decode(#"""
        {"type":"approval_request","options":[{"decision":"accept"},{"decision":"acceptAlways","warning":"谨慎"},
        {"decision":"acceptForSession"},{"decision":"decline"},{"decision":"other"}]}
        """#)
        let context = T3Mapping.approval(request: request, item: approval, threadId: "t")!
        precondition(context.request.options.count == 4 && context.decisions["other"] == nil)
        precondition(context.request.optionWarnings?.values.first == "谨慎")
        let unknown = try decode(#"{"type":"approval_request","options":[{"decision":"future"}]}"#)
        precondition(T3Mapping.approval(request: request, item: unknown, threadId: "t")?.decisions.isEmpty == true)
        let task = try decode(#"{"id":"task","title":"测试","projectId":"p","schedule":{"type":"interval","everyMs":60000},"webhook":{}}"#)
        let parsed = T3Mapping.scheduledTask(task)
        precondition(parsed?.definition?.field("webhook") == nil && parsed?.scheduleText == "每 1 分钟")
        precondition(parsed?.definition?.t3String("projectId") == "p")

        // 子代理映射与限额自动继续协议检查
        let shellWithSubagentsAndLimit = try decode(#"""
        {
          "projects": [{"id":"proj-1","title":"Demo","workspaceRoot":"/tmp/demo"}],
          "threads": [
            {
              "id":"parent-1","projectId":"proj-1","title":"主会话","createdAt":"2026-12-13T10:00:00Z","updatedAt":"2026-12-13T10:05:00Z",
              "status":"failed","latestRunId":"run-99","lastErrorClass":"usage_limit","usageLimitResetAt":"2026-12-13T12:00:00Z",
              "limitRecovery":{"runId":"run-99","resetAt":"2026-12-13T12:00:00Z","autoResume":true}
            },
            {
              "id":"sub-1","projectId":"proj-1","title":"子代理 A","createdAt":"2026-12-13T10:01:00Z","updatedAt":"2026-12-13T10:06:00Z",
              "status":"running","activeRunId":"run-sub-1","latestRunId":"run-sub-1",
              "lineage":{"parentThreadId":"parent-1","relationshipToParent":"subagent"}
            },
            {
              "id":"sub-2","projectId":"proj-1","title":"子代理 B","createdAt":"2026-12-13T10:02:00Z","updatedAt":"2026-12-13T10:04:00Z",
              "status":"idle",
              "lineage":{"parentThreadId":"parent-1","relationshipToParent":"subagent"}
            }
          ]
        }
        """#)
        let mappedSessions = T3Mapping.sessions(shell: shellWithSubagentsAndLimit, config: config)
        let mappedSubagents = T3Mapping.subagentsByParent(shell: shellWithSubagentsAndLimit, config: config)
        precondition(mappedSessions.count == 1 && mappedSessions[0].id == "parent-1")
        precondition(mappedSessions[0].totalSubagentCount == 2 && mappedSessions[0].activeSubagentCount == 1)
        precondition(mappedSessions[0].isRateLimited && mappedSessions[0].isAutoResumeScheduled)
        precondition(mappedSessions[0].effectiveLimitResetAt == "2026-12-13T12:00:00Z")
        precondition(mappedSubagents["parent-1"]?.map(\.id) == ["sub-1", "sub-2"])
        precondition(mappedSubagents["parent-1"]?.first?.isSubagent == true)
        precondition(mappedSubagents["parent-1"]?.first?.subagentParentId == "parent-1")

        let unread = try decode(#"{"id":"unread","latestRunCompletedAt":"2026-12-13T10:06:00Z","lastVisitedAt":"2026-12-13T10:05:00Z"}"#)
        precondition(T3Mapping.session(row: unread, project: nil, providerLabel: nil, archived: false)?.unread == true)
        let quiet = try decode(#"{"id":"quiet","latestRunQuiet":true,"latestRunCompletedAt":"2026-12-13T10:06:00Z","lastVisitedAt":"2026-12-13T10:05:00Z"}"#)
        precondition(T3Mapping.session(row: quiet, project: nil, providerLabel: nil, archived: false)?.unread == false)

        let cmdPayload = T3Mapping.limitRecoveryCommandPayload(
            threadId: "parent-1", runId: "run-99", resetAt: "2026-12-13T12:00:00Z", autoResume: true, snooze: true
        )
        precondition(cmdPayload.t3String("type") == "thread.metadata.update")
        precondition(cmdPayload.t3String("threadId") == "parent-1")
        precondition(cmdPayload.field("limitRecovery")?.t3Bool("autoResume") == true)
        precondition(cmdPayload.field("limitRecovery")?.t3Bool("snooze") == true)
        let autoConfig = try decode(#"{"settings":{"autoResumeLimitedThreads":true}}"#)
        precondition(T3Mapping.autoResumeLimitedThreads(config: autoConfig) == true)
        precondition(T3Mapping.autoResumeSettingPatch(true).t3Bool("autoResumeLimitedThreads") == true)

        // 已卸载或禁用的内置提供商（如卸载后的 OpenCode）不应出现在订阅额度中
        let ghostOpenCodeConfig = try decode(#"""
        {
          "providers": [
            {"instanceId":"codex","driver":"codex","enabled":true,"installed":true,"status":"ready","usageLimits":{"windows":[{"label":"Session","usedPercent":20}]}},
            {"instanceId":"opencode","driver":"opencode","enabled":false,"installed":false,"status":"unavailable","usageLimits":{"needsUsageAccess":true}}
          ]
        }
        """#)
        precondition(T3Mapping.usageLimitAccounts(config: ghostOpenCodeConfig).map(\.id) == ["codex"])

        shellCacheFixture(config)
        try checkHTMLRenderMapping()
        try checkDynamicOptionDescriptorsAndProjectOverrides()
        try checkFullT3AlignmentMapping()
        print("配置重连、删除实例、能力引用、双实例、零值、空额度、未知审批、任务定义、子代理与限额自动继续检查通过")
        print("模型隐藏、旧会话、实例隔离、排序、项目默认值、引擎可用性、自定义、收藏与配置更新检查通过")
    }

    static func checkDynamicOptionDescriptorsAndProjectOverrides() throws {
        func decode(_ raw: String) throws -> CodeJSONValue {
            try JSONDecoder().decode(CodeJSONValue.self, from: Data(raw.utf8))
        }
        let codexConfig = try decode(#"""
        {
          "settings": {
            "defaultRuntimeMode": "approval-required",
            "defaultModelSelection": {
              "instanceId": "codex",
              "model": "gpt-5.3-codex-alias",
              "options": [
                {"id": "reasoningEffort", "value": "ultra"},
                {"id": "serviceTier", "value": "ultrafast"}
              ]
            },
            "projectSettingsOverrides": {
              "proj-fast": {
                "defaultRuntimeMode": "full-access"
              }
            }
          },
          "providers": [
            {
              "instanceId": "codex",
              "driver": "codex",
              "enabled": true,
              "status": "ready",
              "models": [
                {
                  "slug": "gpt-5.3-codex",
                  "name": "GPT-5.3 Codex",
                  "aliases": ["gpt-5.3-codex-alias"],
                  "isDefault": true,
                  "capabilities": {
                    "optionDescriptors": [
                      {
                        "id": "reasoningEffort",
                        "label": "Reasoning",
                        "type": "select",
                        "role": "reasoning",
                        "currentValue": "ultra",
                        "options": [
                          {"id": "none", "label": "None"},
                          {"id": "minimal", "label": "Minimal"},
                          {"id": "low", "label": "Low"},
                          {"id": "medium", "label": "Medium", "isDefault": true},
                          {"id": "high", "label": "High"},
                          {"id": "xhigh", "label": "Extra High"},
                          {"id": "max", "label": "Max"},
                          {"id": "ultra", "label": "Ultra"},
                          {"id": "persistent", "label": "Persistent"}
                        ]
                      },
                      {
                        "id": "serviceTier",
                        "label": "Service Tier",
                        "type": "select",
                        "currentValue": "default",
                        "options": [
                          {"id": "default", "label": "Standard", "isDefault": true},
                          {"id": "fast", "label": "Fast"},
                          {"id": "ultrafast", "label": "Ultrafast"}
                        ]
                      },
                      {
                        "id": "cyberAccessProgram",
                        "label": "Cyber Access",
                        "type": "select",
                        "options": [
                          {"id": "standard", "label": "Standard"},
                          {"id": "daybreakBlue", "label": "Daybreak Blue"}
                        ]
                      }
                    ]
                  }
                }
              ]
            }
          ]
        }
        """#)
        let catalog = T3Mapping.modelCatalog(config: codexConfig)
        guard let model = catalog.visible("codex").first else {
            fatalError("Expected codex model in catalog")
        }
        // 9 档 Codex 思考强度完整保留，不合并 minimal/low 或 xhigh/max，不丢失 ultra/persistent
        precondition(model.reasoningChoices.map(\.id) == ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
        precondition(model.defaultThinking == "ultra")
        precondition(model.reasoningDisplayLabel(for: "ultra") == "Ultra")
        precondition(model.reasoningDisplayLabel(for: "persistent") == "Persistent")
        precondition(model.reasoningDisplayLabel(for: "minimal") == "极低")
        precondition(model.reasoningDisplayLabel(for: "low") == "低")
        precondition(model.reasoningDisplayLabel(for: "xhigh") == "超高")
        precondition(model.reasoningDisplayLabel(for: "max") == "最大")
        precondition(model.extraOptionDescriptors.map(\.id) == ["serviceTier", "cyberAccessProgram"])
        // aliases 匹配与项目级 defaultRuntimeMode
        precondition(model.matchesModelID("gpt-5.3-codex-alias"))
        precondition(model.matchesModelID("codex/gpt-5.3-codex-alias"))
        let defaultSelection = catalog.selection(for: nil)
        precondition(defaultSelection?.t3String("model") == "gpt-5.3-codex-alias")
        precondition(T3Mapping.thinkingLevel(selection: defaultSelection, reasoningOptionId: "reasoningEffort") == "ultra")
        let extraOpts = T3Mapping.modelOptions(selection: defaultSelection, reasoningOptionId: "reasoningEffort")
        precondition(extraOpts?["serviceTier"]?.stringValue == "ultrafast")
        precondition(extraOpts?["reasoningEffort"] == nil)
        precondition(catalog.runtimeMode(for: nil) == "approval-required")
        precondition(catalog.runtimeMode(for: "proj-fast") == "full-access")
        print("动态 optionDescriptors（Codex 9 档思考强度/ultra/persistent/serviceTier）、aliases 与项目 runtimeMode 检查通过")
    }

    static func checkFullT3AlignmentMapping() throws {
        func decode(_ raw: String) throws -> CodeJSONValue {
            try JSONDecoder().decode(CodeJSONValue.self, from: Data(raw.utf8))
        }
        func map(_ raw: String, plans: [String: CodeJSONValue] = [:]) throws -> CodeTimelineItem {
            let val = try decode(raw)
            guard let item = T3Mapping.timelineEntry(val, model: "gpt-5", engine: "codex", plans: plans)?.item else {
                fatalError("Expected mapped timeline item for: \(raw)")
            }
            return item
        }

        // P0-1: 仅含附件无正文的 assistant_message 不被过滤，且在 visibleResponseItemIDs 中可见
        let imageOnlyAssistant = try map(#"{"id":"a-img","type":"assistant_message","status":"completed","text":"","attachments":[{"type":"image","id":"att-1","name":"out.png","mimeType":"image/png","sizeBytes":1234}]}"#)
        precondition(imageOnlyAssistant.hasAttachments)
        precondition(CodeTimelineItem.visibleResponseItemIDs(in: [imageOnlyAssistant], isRunning: false).contains("a-img"))
        var imageOnlyChanged = imageOnlyAssistant
        imageOnlyChanged.attachments = nil
        precondition(!CodeTimelineGroupIndex.sameSummaryInputs(imageOnlyAssistant, imageOnlyChanged))

        // P0-2: send_to_user / sentMessage 提升为主正文
        let sentMsg = try map(#"{"id":"dt-sent","type":"dynamic_tool","toolName":"send_to_user","status":"completed","output":{"sentMessage":"阶段汇报完成"}}"#)
        precondition(sentMsg.role == "assistant" && sentMsg.itemKind == "sent_message" && sentMsg.text == "阶段汇报完成")
        precondition(CodeTimelineItem.visibleResponseItemIDs(in: [sentMsg], isRunning: false).contains("dt-sent"))

        // P0-3: viewedImagePath + 工具图片输出
        let viewedTool = try map(#"{"id":"dt-view","type":"dynamic_tool","toolName":"read_file","status":"completed","viewedImagePath":"/tmp/a.png","output":{"content":[{"type":"image","data":"AQID","mimeType":"image/png"}]}}"#)
        precondition(viewedTool.viewedImages?.first?.path == "/tmp/a.png")
        precondition(viewedTool.toolCall?.outputImages?.first?.dataBase64 == "AQID")
        // 工具图片仅在活动详情展开，翻页后仍需保留原路径和输出，主对话不重复挂载图片。
        let imageGroups = CodeTimelineGroup.build(from: [viewedTool])
        precondition(imageGroups.count == 1 && imageGroups[0].isResponse)
        precondition(!imageGroups[0].visibleCompletedIDs.contains(viewedTool.id))
        precondition(!CodeTimelineItem.visibleResponseItemIDs(in: [viewedTool], isRunning: true).contains(viewedTool.id))
        precondition(imageGroups[0].items.first?.viewedImages?.first?.path == "/tmp/a.png")
        precondition(imageGroups[0].tools.first?.outputImages?.first?.dataBase64 == "AQID")

        // P0-5: 省略标记保留（含 reasoning textOmitted、file_change diffOmitted、dynamic_tool outputOmitted）
        let omittedReason = try map(#"{"id":"r-omit","type":"reasoning","status":"completed","text":"","textOmitted":true}"#)
        precondition(omittedReason.isContentOmitted && !omittedReason.thinking.isEmpty)
        let omittedDiff = try map(#"{"id":"fc-omit","type":"file_change","status":"completed","fileName":"A.swift","diffOmitted":true}"#)
        precondition(omittedDiff.toolCall?.isContentOmitted == true)
        let omittedDyn = try map(#"{"id":"dt-omit","type":"dynamic_tool","toolName":"bash","status":"completed","outputOmitted":true}"#)
        precondition(omittedDyn.toolCall?.isContentOmitted == true)

        // P0-6 & P0-7: secret_request / feedback_request / link_request / handoff_request
        let secret = try map(#"{"id":"sec-1","type":"secret_request","label":"API Key","reason":"需要访问接口","secretStatus":"pending","fields":[{"name":"token","label":"Token","secret":true}]}"#)
        precondition(secret.secretRequest?.status == "pending" && secret.secretRequest?.fields?.count == 1)
        let feedback = try map(#"{"id":"fb-1","type":"feedback_request","feedbackStatus":"pending","preview":{"kind":"bug","subject":"超时","expected":"1s","actual":"30s","workaround":"重试"}}"#)
        precondition(feedback.feedbackRequest?.subject == "超时" && feedback.feedbackRequest?.status == "pending")
        let linkReq = try map(#"{"id":"lk-1","type":"link_request","reason":"连接远端","hint":"vps","linkStatus":"pending"}"#)
        precondition(linkReq.linkRequest?.hint == "vps" && linkReq.linkRequest?.status == "pending")
        let handoffReq = try map(#"{"id":"ho-1","type":"handoff_request","label":"Mac Mini","handoffStatus":"pending","continuationPrompt":"继续构建"}"#)
        precondition(handoffReq.handoffRequest?.label == "Mac Mini" && handoffReq.handoffRequest?.status == "pending")

        // P0-8 & P0-9: notification / thread_created / fork / handoff
        let notif = try map(#"{"id":"n-1","type":"notification","title":"构建完成","summary":"全部通过","outcome":"success"}"#)
        precondition(notif.threadEvent?.eventKind == "notification" && notif.threadEvent?.summary == "全部通过")
        let bgNoise = try decode(#"{"id":"n-bg","type":"notification","source":{"kind":"background_task"},"summary":"Background activity updated","outcome":"updated"}"#)
        precondition(T3Mapping.timelineEntry(bgNoise, model: "gpt-5", engine: "codex", plans: [:]) == nil)
        let bgNoiseStringSource = try decode(#"{"id":"n-bg-2","type":"notification","source":"background_task","summary":"Background activity updated","outcome":"updated"}"#)
        precondition(T3Mapping.timelineEntry(bgNoiseStringSource, model: "gpt-5", engine: "codex", plans: [:]) == nil)
        let bgWithDetail = try map(#"{"id":"n-bg-detail","type":"notification","source":"background_task","summary":"Background activity updated","detail":"日志详情","outcome":"updated"}"#)
        precondition(bgWithDetail.threadEvent?.eventKind == "notification" && bgWithDetail.threadEvent?.detail == "日志详情")
        let created = try map(#"{"id":"tc-1","type":"thread_created","title":"子任务","targetThreadId":"thr-99","targetModel":"gpt-5"}"#)
        precondition(created.threadEvent?.eventKind == "thread_created" && created.threadEvent?.targetThreadId == "thr-99")
        let forked = try map(#"{"id":"fk-1","type":"fork","targetThreadId":"thr-100"}"#)
        precondition(forked.threadEvent?.eventKind == "fork" && forked.threadEvent?.targetThreadId == "thr-100")
        let handoff = try map(#"{"id":"hf-1","type":"handoff","toModel":"claude-4","strategy":"portable_context","summary":"已交接"}"#)
        precondition(handoff.threadEvent?.eventKind == "handoff" && handoff.threadEvent?.targetModel == "claude-4")

        // P1-4: proposed_plan 绑定 plan 状态
        let plans = ["plan-1": try decode(#"{"id":"plan-1","status":"implemented"}"#)]
        let planItem = try map(#"{"id":"pp-1","type":"proposed_plan","planId":"plan-1","markdown":"1. 改代码","streaming":false}"#, plans: plans)
        precondition(planItem.threadEvent?.planId == "plan-1" && planItem.threadEvent?.planStatus == "implemented")

        // P1-5: subagent & delegate_task childThreadId
        let sub = try map(#"{"id":"sa-1","type":"subagent","title":"审计","status":"completed","childThreadId":"thr-child","prompt":"检查","result":"完成"}"#)
        precondition(sub.toolCall?.childThreadId == "thr-child" && sub.threadEvent?.targetThreadId == "thr-child")
        let del = try map(#"{"id":"dt-del","type":"dynamic_tool","toolName":"delegate_task","status":"completed","output":{"thread":{"threadId":"thr-del","title":"并行修复"}}}"#)
        precondition(del.toolCall?.childThreadId == "thr-del" && del.threadEvent?.targetThreadId == "thr-del")

        // P1-6: t3McpApp & homeWidgetId
        let mcpApp = try map(#"{"id":"dt-app","type":"dynamic_tool","toolName":"chart_view","status":"completed","output":{"t3McpApp":{"resourceUri":"ui://chart/1","server":"viz","title":"图表"}}}"#)
        precondition(mcpApp.mcpApp?.resourceUri == "ui://chart/1" && mcpApp.mcpApp?.server == "viz")
        let widget = try map(#"{"id":"dt-w","type":"dynamic_tool","toolName":"t3_widget_set","status":"completed","output":{"widget":{"id":"w-1","title":"额度卡片"}}}"#)
        precondition(widget.homeWidget?.widgetId == "w-1" && widget.homeWidget?.title == "额度卡片")

        // P1-7: preview_recording_stop
        let rec = try map(#"{"id":"dt-rec","type":"dynamic_tool","toolName":"preview_recording_stop","status":"completed","output":{"attachmentId":"vid-1","fileName":"demo.mp4","mimeType":"video/mp4"}}"#)
        precondition(rec.itemKind == "preview_recording" && rec.attachments?.first?.id == "vid-1")

        // P1-8: 已回答 user_input_request & 已处理 approval_request
        let qa = try map(#"{"id":"ui-1","type":"user_input_request","status":"completed","questions":[{"id":"q1","header":"部署环境","question":"发哪里？","options":[]}],"questionAnswer":{"requestId":"req-1","answers":{"q1":"staging"}}}"#)
        precondition(qa.threadEvent?.eventKind == "user_input_answered" && qa.threadEvent?.answeredPairs?.first?.answer == "staging")
        let emptyAnswer = try map(#"{"id":"ui-empty","type":"user_input_request","status":"completed","questions":[{"id":"one","header":"Choice","options":[{"label":"Use default","value":""}]},{"id":"two","header":"Sizes"}],"questionAnswer":{"requestId":"req-empty","answers":{"one":"","two":[]}}}"#)
        precondition(emptyAnswer.threadEvent?.answeredPairs?.map(\.answer) == ["Use default", "（未选择）"])
        let apprResolved = try map(#"{"id":"ap-1","type":"approval_request","status":"completed","requestKind":"command","prompt":"npm test","decision":"accept"}"#)
        precondition(apprResolved.threadEvent?.eventKind == "approval_resolved" && apprResolved.threadEvent?.outcome == "accept")

        // P1-9: Question option preview & MCP form elicitation
        let uiReq = try decode(#"{"id":"r-ui","status":"pending","kind":"user_input","createdAt":"2026-01-01T00:00:00Z"}"#)
        let uiItem = try decode(#"{"id":"i-ui","type":"user_input_request","requestId":"r-ui","questions":[{"id":"q1","header":"配色","question":"选哪套？","options":[{"label":"暖色","description":"米白底","value":"warm","preview":"bg: #FAF9F5"}]}]}"#)
        let uiMapped = T3Mapping.approval(request: uiReq, item: uiItem, threadId: "t1")
        precondition(uiMapped?.request.questions?.first?.options.first?.preview == "bg: #FAF9F5")

        let mcpReq = try decode(#"{"id":"r-mcp","status":"pending","kind":"mcp-elicitation","createdAt":"2026-01-01T00:00:00Z"}"#)
        let mcpItem = try decode(#"{"id":"i-mcp","type":"approval_request","requestId":"r-mcp","requestKind":"mcp-elicitation","elicitation":{"mode":"form","message":"填写仓库配置","requestedSchema":{"type":"object","properties":{"branch":{"type":"string","title":"分支"},"dryRun":{"type":"boolean","title":"仅预演"}},"required":["branch"]}}}"#)
        let mcpMapped = T3Mapping.approval(request: mcpReq, item: mcpItem, threadId: "t1")
        precondition(mcpMapped?.request.method == "mcp_form" && mcpMapped?.request.mcpFormFields?.count == 2)

        // P2-2 / P2-3 / P2-4 / P2-5: todo_list 三态 / error retry+verificationUrl / mcpSignIn / checkpoint+compaction / search 格式化
        let todo = try map(#"{"id":"td-1","type":"todo_list","steps":[{"id":"s1","text":"查日志","status":"completed"},{"id":"s2","text":"修代码","status":"running"}]}"#)
        precondition(todo.todoSteps?.count == 2 && todo.todoSteps?[1].status == "running")

        let errItem = try map(#"{"id":"e-1","type":"error","failure":{"class":"provider_error","message":"需验证","verificationUrl":"https://accounts.google.com/signin/continue"},"retry":{"attempt":2,"maxAttempts":3,"retryDelayMs":5000}}"#)
        precondition(errItem.errorDetail?.retryAttempt == 2 && errItem.errorDetail?.verificationUrl != nil)

        let signIn = try map(#"{"id":"sn-1","type":"system_notice","message":"请登录 Notion MCP","mcpSignIn":{"server":"notion","requested":true}}"#)
        precondition(signIn.mcpSignIn?.server == "notion" && signIn.mcpSignIn?.requested == true)

        let cp = try map(#"{"id":"cp-1","type":"checkpoint","checkpointId":"c1","files":[{"path":"a.swift","additions":5,"deletions":2}],"filesTotal":{"fileCount":1,"additions":5,"deletions":2}}"#)
        precondition(cp.threadEvent?.eventKind == "checkpoint" && cp.threadEvent?.fileCount == 1)

        let comp = try map(#"{"id":"cm-1","type":"compaction","beforeTokenCount":200000,"afterTokenCount":12000,"summary":"已保留关键设计决策"}"#)
        precondition(comp.compactionSummary == "已保留关键设计决策")

        let fs = try map(#"{"id":"fs-1","type":"file_search","pattern":"TODO","results":[{"fileName":"App.swift","line":42,"preview":"// TODO fix"}]}"#)
        precondition(fs.toolCall?.output.contains("App.swift:42") == true)
        let ws = try map(#"{"id":"ws-1","type":"web_search","patterns":["swiftui"],"results":[{"title":"Apple Docs","url":"https://developer.apple.com","snippet":"SwiftUI guide"}]}"#)
        precondition(ws.toolCall?.output.contains("[Apple Docs](https://developer.apple.com)") == true)

        print("T3 全量对齐映射检查（26 项）通过")
    }

    static func checkHTMLRenderMapping() throws {
        // 1. MCP content[].text 嵌套 JSON（真实 pi/claude 会话格式）
        let mcpProjection = try JSONDecoder().decode(CodeJSONValue.self, from: Data(#"""
        {
          "thread": { "id": "t-html", "providerInstanceId": "pi" },
          "turnItems": [
            {
              "id": "item-html-mcp",
              "ordinal": 10,
              "runId": "run-1",
              "type": "dynamic_tool",
              "status": "completed",
              "toolName": "mcp__t3-code__html_render",
              "input": { "title": "额度圆环 · 三种方案对比", "height": 2000 },
              "output": {
                "content": [
                  {
                    "type": "text",
                    "text": "{\"htmlRender\":{\"attachmentId\":\"att-html-1\",\"title\":\"额度圆环 · 三种方案对比\",\"height\":2000,\"heights\":[[375,1800],[640,1200]]}}"
                  }
                ]
              }
            },
            {
              "id": "item-html-direct",
              "ordinal": 11,
              "runId": "run-1",
              "type": "dynamic_tool",
              "status": "completed",
              "toolName": "t3-code.html_render",
              "output": {
                "htmlRender": {
                  "attachmentId": "att-html-2",
                  "title": "对比图.html",
                  "height": 600
                }
              }
            },
            {
              "id": "item-html-error",
              "ordinal": 12,
              "runId": "run-1",
              "type": "dynamic_tool",
              "status": "completed",
              "toolName": "mcp__t3-code__html_render",
              "output": {
                "isError": true,
                "htmlRender": { "attachmentId": "att-err" }
              }
            },
            {
              "id": "item-text",
              "ordinal": 13,
              "runId": "run-1",
              "type": "assistant_message",
              "status": "completed",
              "phase": "final_answer",
              "text": "上面已渲染预览。"
            }
          ]
        }
        """#.utf8))
        let timeline = mcpProjection.t3Array("turnItems").compactMap {
            T3Mapping.timelineEntry($0, model: nil, engine: "pi")?.item
        }
        let htmlItems = timeline.filter { $0.htmlRender != nil }
        precondition(htmlItems.count == 2)
        precondition(htmlItems[0].id == "item-html-mcp")
        precondition(htmlItems[0].toolCall == nil)
        precondition(htmlItems[0].htmlRender?.attachmentId == "att-html-1")
        precondition(htmlItems[0].htmlRender?.fileName == "额度圆环 · 三种方案对比.html")
        precondition(htmlItems[0].htmlRender?.estimatedHeight(forWidth: 360) == 1800)
        precondition(htmlItems[1].htmlRender?.attachmentId == "att-html-2")
        precondition(htmlItems[1].htmlRender?.fileName == "对比图.html")

        let groups = CodeTimelineGroup.build(from: timeline)
        precondition(groups.count == 1 && groups[0].isResponse)
        precondition(groups[0].visibleCompletedIDs.contains("item-html-mcp"))
        precondition(groups[0].visibleCompletedIDs.contains("item-html-direct"))
        precondition(groups[0].visibleCompletedIDs.contains("item-text"))
        precondition(groups[0].tools.count == 1 && groups[0].tools[0].id == "item-html-error")
        print("T3 html_render 解析、高度匹配与正文提升检查通过")
    }
    /// Unchanged passive/forced reads see the same projection until a shell/config revision.
    static func shellCacheFixture(_ config: CodeJSONValue) {
        var project: CodeJSONValue = .object([
            "id": .string("root"), "title": .string("Repo"), "workspaceRoot": .string("/fixture")
        ])
        var configuration = config

        func row(_ id: String, parent: String? = nil) -> CodeJSONValue {
            var row: [String: CodeJSONValue] = [
                "id": .string(id), "title": .string("Fixture"), "projectId": .string("root"),
                "createdAt": .string("2026-12-12T10:00:00Z"), "updatedAt": .string("2026-12-12T10:00:00Z"),
                "providerInstanceId": .string("codex"),
            ]
            if let parent {
                row["lineage"] = .object([
                    "parentThreadId": .string(parent), "relationshipToParent": .string("subagent"),
                ])
            }
            return .object(row)
        }
        var active = (0..<900).flatMap { id in [row("parent-\(id)"), row("agent-\(id)", parent: "parent-\(id)")] }
        var archived = [row("archived")]
        var shell: CodeJSONValue {
            .object(["threads": .array(active), "archivedThreads": .array(archived), "projects": .array([project])])
        }
        var cache = T3ShellPresentationCache()
        var builds = 0
        func get(_ label: String = "") -> T3ShellPresentation {
            cache.read(label: label, config: configuration) {
                builds += 1
                return shell
            }
        }
        func check(_ actual: T3ShellPresentation, _ label: String = "") {
            let expected = T3Mapping.shellPresentation(shell: shell, config: configuration, label: label)
            precondition(actual.status == expected.status && actual.byID == expected.byID)
            precondition(actual.activeIDs == expected.activeIDs && actual.list.sessions == expected.list.sessions)
            precondition(actual.list.projects == expected.list.projects)
            precondition(actual.list.subagentsByParent == expected.list.subagentsByParent)
        }
        func patch(_ value: CodeJSONValue, _ fields: [String: CodeJSONValue]) -> CodeJSONValue {
            .object((value.objectValue ?? [:]).merging(fields) { _, new in new })
        }

        let first = get()
        check(first)
        precondition(first.list.sessions.count == 901 && first.activeIDs.count == 900)
        precondition(first.byID["agent-1"]?.isSubagent == true && first.byID["archived"]?.archived == true)
        precondition(first.byID["parent-1"]?.totalSubagentCount == 1)
        precondition(first.list.projects?.first?.sessionCount == 900)
        for _ in 0..<30 {
            let repeated = get()
            precondition(repeated.byID["parent-0"]?.archived == false)
        }
        precondition(builds == 1 && cache.rowMappingCount == 1_801,
                     "passive and forced reads of an unchanged index do not rebuild")

        active[1] = patch(active[1], [
            "runtime": .object(["status": .string("running")]), "title": .string("New child")
        ])
        cache.invalidate()
        let running = get()
        check(running)
        precondition(running.byID["parent-0"]?.activeSubagentCount == 1 && cache.rowMappingCount == 1_802)

        archived.append(active.removeFirst())
        cache.invalidate()
        let next = get()
        check(next)
        precondition(!next.activeIDs.contains("parent-0") && next.byID["parent-0"]?.archived == true)
        precondition(next.list.projects?.first?.sessionCount == 899)
        precondition(cache.rowMappingCount == 1_803 && cache.cachedRowCount == 1_801)

        let renamedHost = get("new host label")
        check(renamedHost, "new host label")
        precondition(renamedHost.status.deviceName == "new host label" && cache.rowMappingCount == 1_803)
        precondition(builds == 4)

        // A usage-only update must not invalidate any mapped row.
        configuration = patch(configuration, ["usageLimitSources": .array([])])
        cache.invalidate()
        check(get())
        precondition(cache.rowMappingCount == 1_803)
        let updatedProviders = configuration.t3Array("providers").map { provider in
            provider.t3String("instanceId") == "codex"
                ? patch(provider, ["displayName": .string("New Code engine"), "driver": .string("custom")])
                : provider
        }
        configuration = patch(configuration, ["providers": .array(updatedProviders)])
        cache.invalidate()
        let changedProvider = get()
        check(changedProvider)
        precondition(cache.rowMappingCount == 3_604 && changedProvider.byID["archived"]?.engineLabel == "New Code engine")
        precondition(changedProvider.byID["agent-0"]?.engineDriver == "custom")

        project = patch(project, ["title": .string("Renamed Repo"), "workspaceRoot": .string("/new-root")])
        cache.invalidate()
        let changedProject = get()
        check(changedProject)
        precondition(cache.rowMappingCount == 5_405 && changedProject.byID["archived"]?.cwd == "/new-root")
        precondition(changedProject.byID["agent-0"]?.projectName == "Renamed Repo")

        let newID = row("replacement")
        archived.removeFirst()
        archived.append(newID)
        cache.invalidate()
        let replacement = get()
        check(replacement)
        precondition(replacement.byID["archived"] == nil && replacement.byID["replacement"]?.archived == true)
        precondition(cache.rowMappingCount == 5_406 && cache.cachedRowCount == 1_801)

        cache.reset()
        precondition(cache.cachedRowCount == 0 && cache.rowMappingCount == 0)
        check(get("different Mac"), "different Mac")
        precondition(cache.cachedRowCount == 0 && cache.rowMappingCount == 1_801,
                     "first read and a genuine full snapshot project without priming the incremental memo")

        // Beyond the row limit, keep the whole result but do not keep row data.
        cache.invalidate()
        let overflow = CodeJSONValue.object(["threads": .array((0..<8_193).map { row("large-\($0)") })])
        let complete = cache.read(label: "fixture", config: configuration) { overflow }
        precondition(complete.list.sessions.count == 8_193 && complete.activeIDs.count == 8_193)
        precondition(cache.cachedRowCount == 0 && cache.rowMappingCount == 1_801)
        print("shell row cache: exact output for runtime, archive, provider/project edits, deletion, new host and cap")

        // byID carries previously derived parent counts. Reuse must discard
        // those counts when a child stops/disappears, without losing a count
        // coming from the server's unchanged parent row itself.
        cache.reset()
        let parent = row("parent")
        let serverParent = patch(row("server-parent"), ["runningSubagentCount": .int(3)])
        let child = patch(row("child", parent: "parent"), [
            "runtime": .object(["status": .string("running")]),
        ])
        let serverChild = patch(row("server-child", parent: "server-parent"), [
            "runtime": .object(["status": .string("running")]),
        ])
        active = [parent, serverParent, child, serverChild]
        archived = []
        let originalParents = get()
        check(originalParents)
        precondition(originalParents.byID["parent"]?.runningSubagentCount == 1)
        precondition(originalParents.byID["server-parent"]?.runningSubagentCount == 3)
        active[2] = row("child", parent: "parent")
        cache.invalidate()
        let idleParents = get()
        check(idleParents)
        precondition(idleParents.byID["parent"]?.runningSubagentCount == 0)
        precondition(idleParents.byID["parent"]?.subagentCount == 1)
        active = [parent, serverParent]
        cache.invalidate()
        let noChildren = get()
        check(noChildren)
        precondition(noChildren.byID["parent"]?.subagentCount == nil)
        precondition(noChildren.byID["parent"]?.runningSubagentCount == nil)
        precondition(noChildren.byID["server-parent"]?.subagentCount == nil)
        precondition(noChildren.byID["server-parent"]?.runningSubagentCount == 3)

        // Raw rows with a conflicting id are still projected independently.
        // Removing one duplicate must not leak its archived flag or title.
        cache.reset()
        let liveDuplicate = patch(row("duplicate"), ["title": .string("Live")])
        let newerDuplicate = patch(row("duplicate"), ["title": .string("Newer"), "updatedAt": .string("2027-01-01T00:00:00Z")])
        let archivedDuplicate = patch(row("duplicate"), ["title": .string("Archive")])
        let hidden = patch(row("hidden"), ["lineage": .object(["sideChat": .bool(true)])])
        active = [liveDuplicate, hidden]
        let unique = get()
        check(unique)
        precondition(unique.byID["hidden"] == nil && unique.byID["duplicate"]?.title == "Live")
        active.append(newerDuplicate)
        archived = [archivedDuplicate]
        cache.invalidate()
        let conflicting = get()
        check(conflicting)
        precondition(conflicting.list.sessions.count == 3)
        active = [liveDuplicate, row("hidden")]
        archived = []
        cache.invalidate()
        let deduplicated = get()
        check(deduplicated)
        precondition(deduplicated.byID["duplicate"]?.title == "Live" && deduplicated.byID["duplicate"]?.archived != true)
        precondition(deduplicated.byID["hidden"] != nil)
        active = []
        cache.invalidate()
        check(get())
        precondition(cache.cachedRowCount == 0)
    }

}

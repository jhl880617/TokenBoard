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
        print("配置重连、删除实例、能力引用、双实例、零值、空额度、未知审批、任务定义、子代理与限额自动继续检查通过")
        print("模型隐藏、旧会话、实例隔离、排序、项目默认值、引擎可用性、自定义、收藏与配置更新检查通过")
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

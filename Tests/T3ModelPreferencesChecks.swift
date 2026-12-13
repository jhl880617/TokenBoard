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
        print("模型隐藏、旧会话、实例隔离、排序、项目默认值、引擎可用性、自定义、收藏与配置更新检查通过")
    }
}

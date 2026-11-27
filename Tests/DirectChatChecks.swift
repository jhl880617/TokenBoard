import Foundation

@main
struct DirectChatChecks {
    @MainActor static func main() async throws {
        // 1. Endpoint normalization & protocol paths
        precondition(DirectChatURLHelper.normalizedBaseURL("  https://api.deepseek.com/v1/ ") == "https://api.deepseek.com/v1")

        let openaiChat = try DirectChatURLHelper.resolveEndpoint(
            protocol: .openAICompatible,
            baseURL: "https://api.openai.com/v1",
            model: "gpt-4o",
            useOpenAIResponses: false
        )
        precondition(openaiChat.absoluteString == "https://api.openai.com/v1/chat/completions")

        let openaiResp = try DirectChatURLHelper.resolveEndpoint(
            protocol: .openAICompatible,
            baseURL: "https://api.openai.com",
            model: "gpt-4o",
            useOpenAIResponses: true
        )
        precondition(openaiResp.absoluteString == "https://api.openai.com/v1/responses")

        let zhipuChat = try DirectChatURLHelper.resolveEndpoint(
            protocol: .openAICompatible,
            baseURL: "https://open.bigmodel.cn/api/paas/v4",
            model: "glm-4",
            useOpenAIResponses: false
        )
        precondition(zhipuChat.absoluteString == "https://open.bigmodel.cn/api/paas/v4/chat/completions")

        let anthropicURL = try DirectChatURLHelper.resolveEndpoint(
            protocol: .anthropic,
            baseURL: "https://api.anthropic.com/",
            model: "claude-sonnet-4-20250514"
        )
        precondition(anthropicURL.absoluteString == "https://api.anthropic.com/v1/messages")

        let geminiURL = try DirectChatURLHelper.resolveEndpoint(
            protocol: .gemini,
            baseURL: "https://generativelanguage.googleapis.com",
            model: "models/gemini-2.5-flash",
            stream: true
        )
        precondition(geminiURL.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse")

        precondition(DirectChatURLHelper.supportsNativeWebSearch(protocol: .anthropic, baseURL: "https://api.anthropic.com"))
        precondition(DirectChatURLHelper.supportsNativeWebSearch(protocol: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta"))
        precondition(DirectChatURLHelper.supportsNativeWebSearch(protocol: .openAICompatible, baseURL: "https://api.openai.com/v1"))
        precondition(DirectChatURLHelper.supportsNativeWebSearch(protocol: .openAICompatible, baseURL: "https://openrouter.ai/api/v1"))
        precondition(!DirectChatURLHelper.supportsNativeWebSearch(protocol: .openAICompatible, baseURL: "https://api.deepseek.com/v1"))

        // 2. OpenAI Chat + Reasoning + OpenRouter citations
        var openaiState = DirectSSEStreamState()
        let oaiThinking = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"choices":[{"delta":{"reasoning_content":"先查一下"}}]}"#,
            protocol: .openAICompatible,
            useOpenAIResponses: false,
            state: &openaiState
        )
        precondition(oaiThinking == [.thinking("先查一下")])

        let oaiDeltaAndCite = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"choices":[{"delta":{"content":"结果如下","annotations":[{"type":"url_citation","url_citation":{"url":"https://openai.com/news","title":"OpenAI News"}}]}}],"usage":{"total_tokens":1234}}"#,
            protocol: .openAICompatible,
            useOpenAIResponses: false,
            state: &openaiState
        )
        precondition(oaiDeltaAndCite.count == 2)
        if case .delta(let text) = oaiDeltaAndCite[0] {
            precondition(text == "结果如下")
        } else { preconditionFailure("expected delta") }
        if case .details(let details) = oaiDeltaAndCite[1] {
            precondition(details.sources?.first?.url.absoluteString == "https://openai.com/news")
            precondition(details.sources?.first?.title == "OpenAI News")
            precondition(details.contextTokens == 1234)
        } else { preconditionFailure("expected details") }

        let oaiDone = try DirectChatParsers.parseSSEFrameLine(
            "data: [DONE]",
            protocol: .openAICompatible,
            useOpenAIResponses: false,
            state: &openaiState
        )
        precondition(oaiDone == [.done])

        // 3. OpenAI Responses API web_search_preview + annotation
        var respState = DirectSSEStreamState()
        let respDelta = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"response.output_text.delta","delta":"今日更新"}"#,
            protocol: .openAICompatible,
            useOpenAIResponses: true,
            state: &respState
        )
        precondition(respDelta == [.delta("今日更新")])

        let respAnn = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"response.output_text.annotation.added","annotation":{"type":"url_citation","url":"https://platform.openai.com/docs","title":"OpenAI Docs"}}"#,
            protocol: .openAICompatible,
            useOpenAIResponses: true,
            state: &respState
        )
        if case .details(let details) = respAnn.first {
            precondition(details.sources?.first?.url.absoluteString == "https://platform.openai.com/docs")
        } else { preconditionFailure("expected annotation source") }

        // 4. Anthropic SSE (thinking_delta + web_search_tool_result + text_delta + message_stop)
        var antState = DirectSSEStreamState()
        _ = try DirectChatParsers.parseSSEFrameLine(
            "event: content_block_start",
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        let antQuery = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"server_tool_use","name":"web_search","input":{"query":"Swift 6 release"}}}"#,
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        if case .details(let qDetails) = antQuery.first {
            precondition(qDetails.searchQueries == ["Swift 6 release"])
        } else { preconditionFailure("expected search query") }

        let antResults = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"content_block_start","index":1,"content_block":{"type":"web_search_tool_result","content":[{"type":"web_search_result","url":"https://swift.org/blog","title":"Swift.org"}]}}"#,
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        if case .details(let rDetails) = antResults.first {
            precondition(rDetails.sources?.first?.url.absoluteString == "https://swift.org/blog")
            precondition(rDetails.sources?.first?.title == "Swift.org")
        } else { preconditionFailure("expected anthropic search result") }

        let antThink = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"分析中"}}"#,
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        precondition(antThink == [.thinking("分析中")])

        let antText = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Swift 6 已发布"}}"#,
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        precondition(antText == [.delta("Swift 6 已发布")])

        let antStop = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"type":"message_stop"}"#,
            protocol: .anthropic,
            useOpenAIResponses: false,
            state: &antState
        )
        precondition(antStop == [.done])

        // 5. Gemini SSE (thought + text + google_search grounding)
        var gemState = DirectSSEStreamState()
        let gemParsed = try DirectChatParsers.parseSSEFrameLine(
            #"data: {"candidates":[{"content":{"parts":[{"thought":true,"text":"思考步骤"},{"text":"正式回答"}]},"groundingMetadata":{"webSearchQueries":["Gemini API"],"groundingChunks":[{"web":{"uri":"https://ai.google.dev/gemini-api","title":"Gemini API Docs"}}]}}],"usageMetadata":{"totalTokenCount":512}}"#,
            protocol: .gemini,
            useOpenAIResponses: false,
            state: &gemState
        )
        precondition(gemParsed.count == 3)
        precondition(gemParsed[0] == .thinking("思考步骤"))
        precondition(gemParsed[1] == .delta("正式回答"))
        if case .details(let gDetails) = gemParsed[2] {
            precondition(gDetails.searchQueries == ["Gemini API"])
            precondition(gDetails.sources?.first?.url.absoluteString == "https://ai.google.dev/gemini-api")
            precondition(gDetails.contextTokens == 512)
        } else { preconditionFailure("expected gemini grounding") }

        // 6. DuckDuckGo HTML fallback extraction & uddg decoding
        let sampleHTML = """
        <div class="result">
          <a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com%2Fa%3Fx%3D1&amp;rut=123">Example Title &amp; Docs</a>
          <a class="result__snippet" href="#">Fast <b>summary</b> snippet</a>
          <a rel="nofollow" class="result__a" href="https://duckduckgo.com/y.js?ad_provider=test">Ad Link</a>
        </div>
        """
        let ddg = DirectChatParsers.parseDuckDuckGoHTML(sampleHTML)
        precondition(ddg.count == 1)
        precondition(ddg[0].url.absoluteString == "https://example.com/a?x=1")
        precondition(ddg[0].title == "Example Title & Docs")
        precondition(ddg[0].snippet == "Fast summary snippet")

        try await checkLocalUsage()
        await checkRoutes()
        print("直连 Chat URL 解析、四大格式 SSE 解码、原生引用提取与 DuckDuckGo 检索兜底通过。")
    }

    @MainActor private static func checkLocalUsage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tb-direct-checks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "usage.json")
        let store = DirectChatUsageStore(file: file)
        let config = DirectChatConfig(providerProtocol: .anthropic, baseURL: "https://API.Example.test/v1",
                                      model: "demo", apiKey: "mock-api-key", webSearchMode: .off, tavilyKey: "")
        var usage = DirectChatTokenUsage()
        usage.capture(["message": ["usage": ["input_tokens": 10, "cache_read_input_tokens": 12]]])
        usage.capture(["usage": ["output_tokens": 5]])
        precondition(usage.totalTokens == 27)
        await store.record(usage, config: config, presetID: "custom", completed: false)
        await store.record(.init(), config: config, presetID: "custom", completed: false)
        precondition(store.records.count == 1)
        precondition(DirectChatUsageStore(file: file).records.count == 1)
        let stored = try String(contentsOf: file, encoding: .utf8)
        precondition(!stored.contains(config.apiKey))
        let snapshot = store.merge(with: nil, includeLocal: true)!
        precondition(snapshot.usage.allSatisfy { $0.tokenCount == 27 && $0.requestCount == 1 })
        precondition(snapshot.dailyActivity?.days.first?.models.first?.tokenCount == 27)
        precondition(store.balanceCard(config: config, remote: nil)?.value == "27")
        let key = DirectChatUsageStore.matchKey(for: config)!
        precondition(key.normalizedHost == "api.example.test")
        let remote = DashboardSnapshot(generatedAt: .now, isDemo: false, accounts: [], balances: [], usage: [],
                                       matchKeys: [key])
        precondition(store.balanceCard(config: config, remote: remote) == nil)
        precondition(store.merge(with: remote, includeLocal: true)?.usage.first?.tokenCount == 27)
        var different = config
        different.apiKey = "different-test-key"
        precondition(store.balanceCard(config: different, remote: remote) != nil)
    }

    private static func checkRoutes() async {
        let urls = ["lan", "tailscale", "tunnel"]
        let lan = ConnectionRouter.selection(urls: urls, lanURLs: ["lan"], cellularOnly: false,
                                            mode: .tailscale, preferLAN: true)
        let lanRoutes = await ConnectionRouter.probe(lan) { base, timeout in
            precondition(timeout == (base == "lan" ? 0.75 : 2.5))
            if base == "lan" { try? await Task.sleep(for: .milliseconds(10)) }
            return true
        }
        precondition(lanRoutes.first == "lan")
        let backup = await ConnectionRouter.probe(lan) { base, _ in base != "lan" }
        precondition(backup.first == "tailscale")
        let cellular = ConnectionRouter.selection(urls: urls, lanURLs: ["lan"], cellularOnly: true,
                                                 mode: .tailscale, preferLAN: true)
        let cellRoutes = await ConnectionRouter.probe(cellular) { base, _ in
            precondition(base != "lan")
            return base == "tunnel"
        }
        precondition(cellRoutes.first == "tunnel" && !cellRoutes.contains("lan"))
    }
}

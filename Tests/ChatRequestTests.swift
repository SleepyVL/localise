import Foundation

//Each request must start with the text of the one before it, so the engine can reuse its cache

func runChatRequestTests()
{
    func reply(_ text: String, reasoning: String? = nil) -> ChatMessage
    {
        var message = ChatMessage(role: .assistant, content: text)
        message.reasoning = reasoning
        message.stats = MessageStats(tokensPerSecond: 50, timeToFirstTokenMS: 80, predictedTokens: 9, promptTokens: 20, cachedTokens: 0, stopReason: "Finished")
        message.modelName = "Some model"
        return message
    }

    func text(_ data: Data) -> String
    {
        String(decoding: data, as: UTF8.self)
    }

    //Leaves off the closing bracket so two requests can be compared
    func messagesText(_ data: Data) -> String
    {
        let whole = JSONValue.array(JSONValue.parse(data)?["messages"]?.arrayValue ?? []).text()
        return String(whole.dropLast())
    }

    test("Request: with nothing switched on, a first message is these bytes and no others")
    {
        let body = ChatRequest.body(systemPrompt: nil, history: [ChatMessage(role: .user, content: "Hi")], tools: [], sampling: SamplingSettings())
        expectEqual(text(body), "{\"cache_prompt\":true,\"messages\":[{\"content\":\"Hi\",\"role\":\"user\"}],\"return_progress\":true,\"stream\":true,\"timings_per_token\":true}")
    }

    test("Request: the reply controls add their own keys and nothing else, and at rest the bytes are the same")
    {
        let history = [ChatMessage(role: .user, content: "Hi")]
        let rest = "{\"cache_prompt\":true,\"messages\":[{\"content\":\"Hi\",\"role\":\"user\"}],\"return_progress\":true,\"stream\":true,\"timings_per_token\":true}"
        for chat in [nil, SamplingSettings()]
        {
            let sampling = SamplingSettings.chosen(chat: chat, model: ModelSettings(), app: AppSettings())
            expectEqual(text(ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: sampling, format: nil)), rest)
        }
        let all = SamplingSettings(temperature: 0.7, topP: 0.9, topK: 40, minP: 0.05, repeatPenalty: 1.1)
        expectEqual(text(ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: all)),
                    "{\"cache_prompt\":true,\"messages\":[{\"content\":\"Hi\",\"role\":\"user\"}],\"min_p\":0.05,\"repeat_penalty\":1.1,\"return_progress\":true,"
                    + "\"stream\":true,\"temperature\":0.7,\"timings_per_token\":true,\"top_k\":40,\"top_p\":0.9}")
        let json = ReplyFormat(schema: nil)
        expectEqual(text(ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: SamplingSettings(), format: json)),
                    String(rest.dropLast()) + ",\"response_format\":{\"json_schema\":{\"name\":\"reply\",\"schema\":{\"type\":\"object\"}},\"type\":\"json_schema\"}}")
    }

    test("Request: warming up asks for one token and starts exactly as a real first message does")
    {
        let tools = [ToolSpec(name: "b", description: "second", parameters: .object([:])), ToolSpec(name: "a", description: "first", parameters: .object([:]))]
        let warm = JSONValue.parse(ChatRequest.warmUp(systemPrompt: "Be brief.", tools: tools))
        let real = JSONValue.parse(ChatRequest.body(systemPrompt: "Be brief.", history: [ChatMessage(role: .user, content: "Why is the sky blue?")],
                                                    tools: tools, sampling: SamplingSettings()))
        expectEqual(warm?["max_tokens"]?.intValue, 1)
        expectEqual(warm?["tools"]?.text(), real?["tools"]?.text())
        expectEqual(warm?["messages"]?[0]?.text(), real?["messages"]?[0]?.text())
        expectEqual(warm?["messages"]?.arrayValue?.count, 2)
    }

    test("Request: thinking left on adds nothing, and switched off adds only the engine's own keys")
    {
        let history = [ChatMessage(role: .user, content: "Hi")]
        let plain = ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: SamplingSettings())
        expectEqual(ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: SamplingSettings(), extra: [:]), plain,
                    "with nothing extra the bytes are the same")
        let off: [String: JSONValue] = ["chat_template_kwargs": .object(["enable_thinking": .bool(false)])]
        let body = ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: SamplingSettings(), extra: off)
        expectEqual(text(body), "{\"cache_prompt\":true,\"chat_template_kwargs\":{\"enable_thinking\":false},\"messages\":[{\"content\":\"Hi\",\"role\":\"user\"}],\"return_progress\":true,\"stream\":true,\"timings_per_token\":true}")
        //An engine's settings file can never replace what the app sends
        let greedy: [String: JSONValue] = ["stream": .bool(false), "messages": .array([]), "temperature": .number(2), "seed": .number(7)]
        var chosen = SamplingSettings()
        chosen.temperature = 0.3
        let kept = JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: chosen, extra: greedy))
        expectEqual(kept?["stream"], .bool(true))
        expectEqual(kept?["messages"]?.arrayValue?.count, 1)
        expectEqual(kept?["temperature"], .number(0.3))
        expectEqual(kept?["seed"], .number(7))
    }

    test("Thinking limit: Automatic leaves half of the free context for the answer, and a choice never takes more")
    {
        expectEqual(ThinkingLimit.tokens(choice: nil, contextLength: 16384, used: 384), 8000)
        expectEqual(ThinkingLimit.tokens(choice: 3000, contextLength: 16384, used: 384), 3000)
        expectEqual(ThinkingLimit.tokens(choice: 12000, contextLength: 16384, used: 384), 8000, "a limit the context has no room for")
        expectEqual(ThinkingLimit.tokens(choice: 3000, contextLength: 16384, used: 20000), ThinkingLimit.LEAST, "never nothing, or it would switch thinking off")
        expect(ThinkingLimit.tokens(choice: ThinkingLimit.NONE, contextLength: 16384, used: 0) == nil)
        expect(ThinkingLimit.tokens(choice: nil, contextLength: 0, used: 0) == nil, "a context nobody knows")

        var limit = ThinkingLimit(choice: 1000, contextLength: 16384, limitKey: "cap", messageKey: "words")
        expectEqual(limit.request(used: 0), ["cap": .number(1000), "words": .string("\n\n" + ThinkingLimit.CUT_SHORT)])
        limit.messageKey = nil
        expectEqual(limit.request(used: 0), ["cap": .number(1000)], "an engine that takes no last words is sent none")
        limit.choice = ThinkingLimit.NONE
        expectEqual(limit.request(used: 0), [:])
        expectEqual([nil, 3000, 0].map { ThinkingLimit.name($0) }, ["Automatic", "3,000 tokens", "No limit"])
        expect(ThinkingLimit.cutShort("Row 1 is 19 wide.\n\n" + ThinkingLimit.CUT_SHORT + "\n") && !ThinkingLimit.cutShort("Row 1 is 19 wide."))
    }

    test("Thinking limit: the engine's count is used where there is one, and a guess after it")
    {
        let first = ChatMessage(role: .user, content: String(repeating: "a", count: 284))
        var reply = ChatMessage(role: .assistant, content: "Yes")
        reply.reasoning = String(repeating: "b", count: 3000)
        expectEqual(ThinkingLimit.roughlyUsed(systemPrompt: nil, history: [first], tools: []), 101)
        expectEqual(ThinkingLimit.roughlyUsed(systemPrompt: String(repeating: "s", count: 300), history: [first], tools: []), 201)
        expect(ThinkingLimit.roughlyUsed(systemPrompt: nil, history: [first, reply], tools: []) > 1100, "the thinking goes back too")
        reply.stats = MessageStats(predictedTokens: 1000, promptTokens: 4000, cachedTokens: 0)
        expectEqual(ThinkingLimit.roughlyUsed(systemPrompt: nil, history: [first, reply, first], tools: []), 5101)
        expect(ThinkingLimit.roughlyUsed(systemPrompt: nil, history: [first, reply, first], tools: [], trustCountsFrom: 3) < 1500, "a count from before the chat was cut")
    }

    test("Request: a plain second-turn message, exactly")
    {
        let history = [ChatMessage(role: .user, content: "What is the capital of France?"),
                       reply("Paris.", reasoning: "The user asks about France."),
                       ChatMessage(role: .user, content: "And of Italy?")]
        let body = ChatRequest.body(systemPrompt: AppSettings.composeSystemPrompt(userPrompt: "", skills: []), history: history,
                                    tools: [], sampling: SamplingSettings.chosen(model: ModelSettings(), app: AppSettings()))
        expectEqual(text(body), "{\"cache_prompt\":true,\"messages\":["
            + "{\"content\":\"What is the capital of France?\",\"role\":\"user\"},"
            + "{\"content\":\"Paris.\",\"reasoning_content\":\"The user asks about France.\",\"role\":\"assistant\"},"
            + "{\"content\":\"And of Italy?\",\"role\":\"user\"}"
            + "],\"return_progress\":true,\"stream\":true,\"timings_per_token\":true}")
        let keys = JSONValue.parse(body)?.objectValue?.keys.sorted() ?? []
        expectEqual(keys, ["cache_prompt", "messages", "return_progress", "stream", "timings_per_token"], "no tools, no system prompt, no sampling values, no model name")
    }

    test("Request: sampling values are sent only when they were chosen")
    {
        //Nothing chosen means nothing sent, so the engine's own defaults apply
        let untouched = SamplingSettings.chosen(model: ModelSettings(), app: AppSettings())
        expectEqual(untouched, SamplingSettings())
        let plain = JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: [], tools: [], sampling: untouched))!
        expect(plain["temperature"] == nil && plain["top_p"] == nil && plain["max_tokens"] == nil)

        var app = AppSettings()
        app.temperature = 0.2
        let moved = SamplingSettings.chosen(model: ModelSettings(), app: app)
        expectEqual(moved.temperature, 0.2)
        expect(moved.topP == nil, "top-p was not touched")

        var model = ModelSettings()
        model.topP = 0.5
        let both = SamplingSettings.chosen(model: model, app: app)
        expectEqual(both, SamplingSettings(temperature: 0.2, topP: 0.5))
        model.temperature = 1.1
        expectEqual(SamplingSettings.chosen(model: model, app: app).temperature, 1.1)

        //The chat's choice comes first, then the model's, then the app's
        let chat = SamplingSettings(topP: 0.7, topK: 12, minP: 0.05, repeatPenalty: 1.2)
        let three = SamplingSettings.chosen(chat: chat, model: model, app: app)
        expectEqual(three, SamplingSettings(temperature: 1.1, topP: 0.7, topK: 12, minP: 0.05, repeatPenalty: 1.2))
        let sent = JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: [], tools: [], sampling: three))!
        expect(sent["top_k"] == .number(12) && sent["min_p"] == .number(0.05) && sent["repeat_penalty"] == .number(1.2))
        expect(plain["top_k"] == nil && plain["min_p"] == nil && plain["repeat_penalty"] == nil)
        model.topK = 5
        expect(!model.hasLoadChoices, "none of them is a choice about loading")

        let body = JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: [], tools: [],
                                                    sampling: SamplingSettings(temperature: 0, topP: nil, maxTokens: 256)))!
        expectEqual(body["temperature"]?.doubleValue, 0, "a chosen zero is still sent")
        expect(body["top_p"] == nil)
        expectEqual(body["max_tokens"]?.intValue, 256)
    }

    test("Request: the system prompt and tools appear only when there is one")
    {
        let history = [ChatMessage(role: .user, content: "Hi")]
        for empty in [nil, "", "  \n "] as [String?]
        {
            let body = JSONValue.parse(ChatRequest.body(systemPrompt: empty, history: history, tools: [], sampling: SamplingSettings()))!
            expectEqual(body["messages"]?.arrayValue?.count, 1)
            expectEqual(body["messages"]?[0]?["role"]?.stringValue, "user")
            expect(body["tools"] == nil && body["tool_choice"] == nil)
        }
        let tool = ToolSpec(name: "stub__echo", description: "Echo", parameters: .object(["type": .string("object")]))
        let body = JSONValue.parse(ChatRequest.body(systemPrompt: "Be brief", history: history, tools: [tool], sampling: SamplingSettings()))!
        expectEqual(body["messages"]?[0], .object(["role": .string("system"), "content": .string("Be brief")]))
        expectEqual(body["tools"]?[0]?["function"]?["name"]?.stringValue, "stub__echo")
    }

    test("Request: each turn's request starts with the whole of the one before it")
    {
        let tools = [ToolSpec(name: "b__two", description: "Two", parameters: .object(["type": .string("object")])),
                     ToolSpec(name: "a__one", description: "One", parameters: .object(["type": .string("object")]))]
        var call = reply("", reasoning: "I should look that up.")
        call.toolCalls = [ToolCall(id: "c1", name: "a__one", arguments: "{\"q\":\"x\"}")]
        var result = ChatMessage(role: .tool, content: "found it")
        result.toolCallID = "c1"
        result.toolName = "a__one"
        let turns: [ChatMessage] = [ChatMessage(role: .user, content: "First question"), reply("First answer", reasoning: "thinking one"),
                                    ChatMessage(role: .user, content: "Look it up"), call, result, reply("Second answer"),
                                    ChatMessage(role: .user, content: "Third question"), reply("Third answer", reasoning: "thinking three"),
                                    ChatMessage(role: .user, content: "Fourth question")]
        var earlier: String?
        var sent = 0
        for end in turns.indices where turns[end].role == .user || turns[end].role == .tool
        {
            let body = ChatRequest.body(systemPrompt: "Be brief", history: Array(turns[...end]), tools: tools, sampling: SamplingSettings())
            let now = messagesText(body)
            if let earlier { expect(now.hasPrefix(earlier), "request \(sent + 1) rewrote something request \(sent) had sent") }
            earlier = now
            sent += 1
        }
        expectEqual(sent, 5)
    }

    test("Request: tools go out in the same order however they were listed")
    {
        let one = ToolSpec(name: "a__one", description: "One", parameters: .object(["type": .string("object"), "properties": .object(["z": .object([:]), "a": .object([:])])]))
        let two = ToolSpec(name: "b__two", description: "Two", parameters: .object(["type": .string("object")]))
        let history = [ChatMessage(role: .user, content: "Hi")]
        let forwards = ChatRequest.body(systemPrompt: nil, history: history, tools: [one, two], sampling: SamplingSettings())
        let backwards = ChatRequest.body(systemPrompt: nil, history: history, tools: [two, one], sampling: SamplingSettings())
        expectEqual(forwards, backwards)
        expectEqual(JSONValue.parse(forwards)?["tools"]?[0]?["function"]?["name"]?.stringValue, "a__one")
    }

    test("Request: tool calls and results go back in the API's shape, with the thinking that led to them")
    {
        var assistant = ChatMessage(role: .assistant)
        assistant.toolCalls = [ToolCall(id: "c1", name: "stub__echo", arguments: "{\"text\":\"x\"}")]
        assistant.reasoning = "I will echo it."
        var result = ChatMessage(role: .tool, content: "x")
        result.toolCallID = "c1"
        result.toolName = "stub__echo"
        let sent = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .user, content: "go"), assistant, result])
        expectEqual(sent.count, 3)
        expectEqual(sent[1]["content"]?.stringValue, "")
        expectEqual(sent[1]["reasoning_content"]?.stringValue, "I will echo it.", "the template decides what to do with it")
        expectEqual(sent[1]["tool_calls"]?[0], JSONValue.parse("{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"stub__echo\",\"arguments\":\"{\\\"text\\\":\\\"x\\\"}\"}}"))
        expectEqual(sent[2], .object(["role": .string("tool"), "content": .string("x"), "tool_call_id": .string("c1"), "name": .string("stub__echo")]))
        let plain = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .assistant, content: "Hello")])
        expect(plain[0]["reasoning_content"] == nil)
    }

    test("Request: a failed or empty reply is left out, and the messages either side go as one")
    {
        var failed = ChatMessage(role: .assistant)
        failed.error = "The engine stopped answering."
        var thinkingOnly = ChatMessage(role: .assistant)
        thinkingOnly.reasoning = "Stopped while still thinking"
        let sent = ChatRequest.messages(systemPrompt: nil, history: [
            ChatMessage(role: .user, content: "First try"), failed,
            ChatMessage(role: .user, content: "Second try"), thinkingOnly,
            ChatMessage(role: .user, content: "Third try")])
        expectEqual(sent.count, 1, "templates that insist on taking turns would refuse three user messages in a row")
        expectEqual(sent[0]["content"]?.stringValue, "First try\n\nSecond try\n\nThird try")
        var partial = ChatMessage(role: .assistant, content: "Half an answer")
        partial.error = "The engine closed the connection before the reply was finished."
        let kept = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .user, content: "Go"), partial, ChatMessage(role: .user, content: "Carry on")])
        expectEqual(kept.compactMap { $0["role"]?.stringValue }, ["user", "assistant", "user"])
    }

    test("Request: every tool call is answered, and only calls are answered")
    {
        var assistant = ChatMessage(role: .assistant)
        assistant.toolCalls = [ToolCall(id: "c1", name: "fs__read", arguments: "{}"), ToolCall(id: "c2", name: "fs__list", arguments: "{}")]
        //Every tool call needs an answer, even an empty one
        var failed = ChatMessage(role: .tool)
        failed.toolCallID = "c1"
        failed.error = "The tool reported an error"
        //A result for a call nobody made
        var stray = ChatMessage(role: .tool, content: "who asked?")
        stray.toolCallID = "c9"
        //The app quit before c2 ran, so nothing was saved for it
        let sent = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .user, content: "read it"), assistant, failed, stray,
                                                                    ChatMessage(role: .user, content: "and now?")])
        expectEqual(sent.compactMap { $0["role"]?.stringValue }, ["user", "assistant", "tool", "tool", "user"])
        expectEqual(sent[2]["tool_call_id"]?.stringValue, "c1")
        expectEqual(sent[3]["tool_call_id"]?.stringValue, "c2")
        expectEqual(sent[3]["content"]?.stringValue, ChatRequest.NOT_RUN)
        let ending = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .user, content: "read it"), assistant])
        expectEqual(ending.compactMap { $0["tool_call_id"]?.stringValue }, ["c1", "c2"])
    }

    test("Request: a huge tool result is cut the same way every time, and the saved copy is not touched")
    {
        var assistant = ChatMessage(role: .assistant)
        assistant.toolCalls = [ToolCall(id: "c1", name: "web__fetch", arguments: "{}")]
        var page = ChatMessage(role: .tool, content: String(repeating: "word ", count: 20_000))
        page.toolCallID = "c1"
        let history = [ChatMessage(role: .user, content: "fetch"), assistant, page]
        let first = ChatRequest.messages(systemPrompt: nil, history: history, toolResultLimit: 8192)
        let again = ChatRequest.messages(systemPrompt: nil, history: history + [ChatMessage(role: .assistant, content: "Done")], toolResultLimit: 8192)
        let sent = first[2]["content"]?.stringValue ?? ""
        expect(sent.hasPrefix(String(page.content.prefix(8192))) && sent.count < 8300, "sent \(sent.count) characters")
        expect(sent.hasSuffix("[cut here: 91808 more characters did not fit in the context]"))
        expectEqual(again[2], first[2], "the same cut on the next turn, so the engine's cache still matches")
        expectEqual(page.content.count, 100_000)
        expectEqual(ChatRequest.messages(systemPrompt: nil, history: history)[2]["content"]?.stringValue?.count, 100_000)
    }

    test("Request: a cut tool result keeps the note the tool left at its end")
    {
        let part = SkillPrompt.part(String(repeating: "one line of a long skill\n", count: 2000), from: 1, limitTokens: 4000)
        expect(part.text.hasSuffix("call the tool again with start_line \(part.text.components(separatedBy: "start_line ").last ?? "")"))
        let cutPart = ChatRequest.limited(part.text, to: 3000)
        expect(cutPart.contains("\n[cut here: "), "the cut is still marked")
        expect(cutPart.hasSuffix(String(part.text.suffix(60))), "the way to read on survives: \(cutPart.suffix(120))")
        expect(cutPart.count < 3100, "and the result is no longer than the limit and the mark: \(cutPart.count)")

        let capped = ToolResultLimit.apply(String(repeating: "word ", count: 20_000), limitTokens: 4000)
        let cutCapped = ChatRequest.limited(capped, to: 3000)
        expect(ToolResultLimit.cut(in: cutCapped) != nil, "the first cut can still be read back: \(cutCapped.suffix(160))")
        expectEqual(ToolResultLimit.cut(in: cutCapped), ToolResultLimit.cut(in: capped))
        expectEqual(ChatRequest.limited(capped, to: 3000), cutCapped, "the same cut every time")

        //A last paragraph in brackets is part of the result, not a note
        let bracketed = String(repeating: "a", count: 3000) + "\n[" + String(repeating: "b", count: 2000) + "]"
        expect(ChatRequest.limited(bracketed, to: 1000).hasSuffix("more characters did not fit in the context]"))
        expectEqual(ChatRequest.limited(part.text, to: part.text.count), part.text)
    }

    test("Request: messages above the cut stay in the chat but are not sent")
    {
        var conversation = Conversation()
        conversation.messages = [ChatMessage(role: .user, content: "Old question"), reply("Old answer"),
                                 ChatMessage(role: .user, content: "New question"), reply("New answer")]
        expectEqual(conversation.sentMessages.count, 4)
        conversation.firstSentID = conversation.messages[2].id
        expectEqual(conversation.sentMessages.map { $0.content }, ["New question", "New answer"])
        expectEqual(conversation.firstSentIndex, 2)
        expectEqual(conversation.messages.count, 4, "nothing is deleted")
        //If the message at the cut is gone, everything is sent
        conversation.firstSentID = UUID()
        expectEqual(conversation.sentMessages.count, 4)
        expect(conversation.firstSentIndex == nil)
    }
}

func runSamplingDefaultsTests()
{
    test("Live reply: the slower the window draws, the less often it does")
    {
        expectEqual(LivePace.next(spent: 0.002), LivePace.QUICKEST, "a quick Mac keeps the quickest pace")
        expectEqual(LivePace.next(spent: 0.015), 0.15, "15 ms of drawing every 150 ms is a tenth of a core")
        expectEqual(LivePace.next(spent: 0.14), LivePace.SLOWEST, "the text never comes in lumps")
        expectEqual(LivePace.next(spent: -1), LivePace.QUICKEST)
        expectEqual(LivePace.next(spent: .nan), LivePace.QUICKEST)
    }

    test("Sampling: the engine's own values are read from its props, for showing only")
    {
        let props = JSONValue.parse("{\"default_generation_settings\":{\"n_ctx\":8192,\"params\":{\"temperature\":0.800000011920929,\"top_p\":0.949999988079071,\"top_k\":40,\"min_p\":0.05000000074505806,\"repeat_penalty\":1.0499999523162842,\"repeat_last_n\":64}}}")
        expectEqual(SamplingDefaults.decode(props: props, modelID: "m"), SamplingDefaults(modelID: "m", temperature: 0.8, topP: 0.95, topK: 40, minP: 0.05, repeatPenalty: 1.05))
        expect(SamplingDefaults.decode(props: JSONValue.parse("{}"), modelID: "m") == nil)
        expect(SamplingDefaults.decode(props: nil, modelID: "m") == nil)
        let partial = JSONValue.parse("{\"default_generation_settings\":{\"params\":{\"temperature\":0.6}}}")
        expectEqual(SamplingDefaults.decode(props: partial, modelID: "m"), SamplingDefaults(modelID: "m", temperature: 0.6, topP: nil))
    }
}

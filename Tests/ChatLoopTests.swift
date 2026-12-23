import Foundation

//Events can arrive from any thread
final class TurnLog
{
    private let lock = NSLock()
    private var events: [ChatEvent] = []
    private var notes: [String] = []
    var task: Task<Void, Never>?

    func add(_ event: ChatEvent)
    {
        lock.withLock { events.append(event) }
    }

    func note(_ text: String)
    {
        lock.withLock { notes.append(text) }
    }

    var allNotes: [String] { lock.withLock { notes } }

    var saved: [ChatMessage]
    {
        lock.withLock
        {
            events.compactMap
            { event -> ChatMessage? in
                switch event
                {
                case .finished(let message), .toolResult(let message): return message
                default: return nil
                }
            }
        }
    }

    var started: Int
    {
        lock.withLock { events.filter { if case .started = $0 { return true } else { return false } }.count }
    }

    var streamedText: String
    {
        lock.withLock
        {
            events.reduce(into: "") { text, event in if case .delta(_, let content, _) = event { text += content } }
        }
    }

    var engineFailures: [ChatMessage]
    {
        lock.withLock { events.compactMap { if case .engineFailed(let message) = $0 { return message } else { return nil } } }
    }

    var contextCounts: [Int]
    {
        lock.withLock { events.compactMap { if case .context(_, let tokens) = $0 { return tokens } else { return nil } } }
    }
}

func runChatLoopTests() async
{
    let folder = temporaryFolder("chat-loop")
    let requestLog = folder.appendingPathComponent("requests.jsonl")
    guard let server = StubServer(script: "stub_chat_server.py", arguments: [requestLog.path]) else
    {
        test("Chat loop: the stub engine starts") { expect(false, "stub_chat_server.py did not start") }
        return
    }
    defer { server.stop() }
    let base = URL(string: "http://127.0.0.1:\(server.port)")!

    //The request bodies the stub got since the last call
    func requests() -> [JSONValue]
    {
        let text = (try? String(contentsOf: requestLog, encoding: .utf8)) ?? ""
        try? FileManager.default.removeItem(at: requestLog)
        return text.split(separator: "\n").compactMap { JSONValue.parse(String($0)) }
    }

    func hooks(_ log: TurnLog, approve: ((ToolCall) async -> ToolDecision)? = nil, execute: ((ToolCall) async -> ToolOutcome)? = nil) -> ChatHooks
    {
        ChatHooks(
            onEvent: { log.add($0) },
            approve:
            { call in
                log.note("asked about \(call.name)")
                return await approve?(call) ?? .allow
            },
            execute:
            { call in
                log.note("ran \(call.name)")
                return await execute?(call) ?? ToolOutcome(text: "result of \(call.name)")
            })
    }

    func turn(_ scenario: String, log: TurnLog, url: URL? = nil, maxToolRounds: Int = ChatRunner.MAX_TOOL_ROUNDS, hooks custom: ChatHooks? = nil) async
    {
        await ChatRunner.run(baseURL: url ?? base, modelName: "stub", systemPrompt: nil,
                             history: [ChatMessage(role: .user, content: "scenario:\(scenario)")], tools: [], sampling: SamplingSettings(),
                             maxToolRounds: maxToolRounds, hooks: custom ?? hooks(log))
    }

    await asyncTest("Chat loop: what a chat adds to its requests is sent on every round, and nothing is added otherwise")
    {
        _ = requests()
        await turn("plain", log: TurnLog())
        expect(requests().first?["chat_template_kwargs"] == nil, "nothing extra unless asked")
        let off: [String: JSONValue] = ["chat_template_kwargs": .object(["enable_thinking": .bool(false)])]
        let log = TurnLog()
        await ChatRunner.run(baseURL: base, modelName: "stub", systemPrompt: nil,
                             history: [ChatMessage(role: .user, content: "scenario:two-tools")], tools: [], sampling: SamplingSettings(),
                             extra: off, hooks: hooks(log))
        let sent = requests()
        expect(sent.count >= 2, "the tool turn made \(sent.count) requests")
        expect(sent.allSatisfy { $0["chat_template_kwargs"]?["enable_thinking"] == .bool(false) }, "each one carried the switch")
    }

    await asyncTest("Chat loop: the thinking limit is worked out again for every round, and does not replace what a chat adds itself")
    {
        _ = requests()
        let log = TurnLog()
        let limit = ThinkingLimit(contextLength: 1000, limitKey: "reasoning_budget_tokens", messageKey: "reasoning_budget_message")
        await ChatRunner.run(baseURL: base, modelName: "stub", systemPrompt: nil,
                             history: [ChatMessage(role: .user, content: "scenario:two-tools")], tools: [], sampling: SamplingSettings(),
                             thinking: limit, hooks: hooks(log))
        let limits = requests().compactMap { $0["reasoning_budget_tokens"]?.intValue }
        expect(limits.count >= 2 && zip(limits, limits.dropFirst()).allSatisfy { $0 > $1 }, "less room each time: \(limits)")
        await ChatRunner.run(baseURL: base, modelName: "stub", systemPrompt: nil,
                             history: [ChatMessage(role: .user, content: "scenario:plain")], tools: [], sampling: SamplingSettings(),
                             extra: ["reasoning_budget_tokens": .number(7)], thinking: limit, hooks: hooks(TurnLog()))
        expectEqual(requests().first?["reasoning_budget_tokens"]?.intValue, 7)
    }

    await asyncTest("Chat loop: a plain reply streams in pieces and ends with the engine's figures")
    {
        _ = requests()
        let log = TurnLog()
        await turn("plain", log: log)
        expectEqual(log.saved.count, 1)
        let reply = log.saved.first
        expectEqual(reply?.content, "Hello there")
        expectEqual(log.streamedText, "Hello there")
        expect(reply?.error == nil && reply?.toolCalls == nil)
        expectEqual(reply?.stats?.stopReason, "Finished")
        expectEqual(reply?.stats?.contextTokens, 125)
        expectEqual(log.contextCounts, [125], "the count is reported when it changes, not with every piece")
        let sent = requests()
        expectEqual(sent.count, 1)
        expectEqual(sent.first?.objectValue?.keys.sorted(), ["cache_prompt", "messages", "return_progress", "stream", "timings_per_token"])
    }

    await asyncTest("Chat loop: a reply that is all thinking says the tokens ran out, and is not sent back as a blank turn")
    {
        _ = requests()
        let log = TurnLog()
        let question = ChatMessage(role: .user, content: "scenario:think-only")
        await ChatRunner.run(baseURL: base, modelName: "stub", systemPrompt: nil, history: [question], tools: [],
                             sampling: SamplingSettings(maxTokens: 5), hooks: hooks(log))
        guard let reply = log.saved.first else { expect(false, "nothing was saved"); return }
        expectEqual(log.saved.count, 1)
        expectEqual(reply.content, "")
        expectEqual(reply.reasoning, "The user wants a story. Let me plan")
        expect(reply.error == nil, "running out of tokens is not a failure")
        expectEqual(reply.stats?.stopReason, MessageStats.TOKEN_LIMIT)
        expect(reply.noAnswerNote?.contains("ran out of tokens while it was still thinking") == true, "note: \(reply.noAnswerNote ?? "none")")
        expectEqual(requests().first?["max_tokens"]?.intValue, 5)

        //With no limit asked for, this means the context filled up
        var full = reply
        full.stats?.stopReason = MessageStats.CONTEXT_FULL
        expect(full.noAnswerNote?.contains("context filled up while the model was still thinking") == true)
        var stopped = reply
        stopped.stats?.stopReason = MessageStats.STOPPED
        expect(stopped.noAnswerNote?.hasPrefix("Stopped while the model was still thinking") == true)
        expect(ChatMessage(role: .assistant, content: "Hello").noAnswerNote == nil)
        var failed = reply
        failed.error = "The engine stopped."
        expect(failed.noAnswerNote == nil)
        expect(question.noAnswerNote == nil)

        //Asking again must not send an empty assistant turn
        let next = ChatMessage(role: .user, content: "And now?")
        let sent = JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: [question, reply, next], tools: [], sampling: SamplingSettings()))
        expectEqual(sent?["messages"]?.arrayValue?.compactMap { $0["role"]?.stringValue }, ["user"])
        expectEqual(sent?["messages"]?[0]?["content"]?.stringValue, "scenario:think-only\n\nAnd now?")
    }

    await asyncTest("Chat loop: Stop in the middle of a reply keeps what had arrived")
    {
        let log = TurnLog()
        let task = Task { await turn("slow", log: log) }
        let deadline = Date().addingTimeInterval(5)
        while log.streamedText.count < 30, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let stoppedAt = Date()
        task.cancel()
        await task.value
        expect(Date().timeIntervalSince(stoppedAt) < 1, "the turn ended \(Date().timeIntervalSince(stoppedAt)) s after Stop")
        let reply = log.saved.first
        expectEqual(log.saved.count, 1)
        expect((reply?.content ?? "").hasPrefix("word0 word1 "), "kept: \(reply?.content.prefix(40) ?? "")")
        expectEqual(reply?.content, log.streamedText, "what is saved is what was on screen")
        expectEqual(reply?.stats?.stopReason, "Stopped")
        expect(reply?.error == nil, "a stop is not a failure")
        expect(reply?.stats?.contextTokens != nil, "figures arrive with every piece, so a stopped reply has them")
    }

    await asyncTest("Chat loop: a stop before the reply starts ends the turn quietly")
    {
        _ = requests()
        let log = TurnLog()
        let task = Task { await turn("plain", log: log) }
        task.cancel()
        await task.value
        expectEqual(log.saved.count, 1)
        expect(log.saved.first?.isEmptyReply == true && log.saved.first?.error == nil)
    }

    await asyncTest("Chat loop: two tool calls in one reply are both run and both answered")
    {
        _ = requests()
        let log = TurnLog()
        await turn("two-tools", log: log)
        expectEqual(log.allNotes, ["asked about first", "ran first", "asked about second", "ran second"])
        let saved = log.saved
        expectEqual(saved.map { $0.role }, [.assistant, .tool, .tool, .assistant])
        expectEqual(saved.first?.toolCalls, [ToolCall(id: "call_first", name: "first", arguments: "{\"a\":1}"),
                                              ToolCall(id: "call_second", name: "second", arguments: "{}")])
        expectEqual(saved.first?.reasoning, "I need both.")
        expectEqual(saved.last?.content, "Hello there")
        let sent = requests()
        expectEqual(sent.count, 2)
        let second = sent.last?["messages"]?.arrayValue ?? []
        expectEqual(second.compactMap { $0["role"]?.stringValue }, ["user", "assistant", "tool", "tool"])
        expectEqual(second[1]["reasoning_content"]?.stringValue, "I need both.", "the thinking before a tool call goes back with it")
        expectEqual(second[2]["content"]?.stringValue, "result of first")
        expectEqual(second[3]["tool_call_id"]?.stringValue, "call_second")
    }

    await asyncTest("Chat loop: after Stop no further tool is asked about or run, and no new request is sent")
    {
        _ = requests()
        let log = TurnLog()
        //Same steps as stopGenerating(): cancel the task, then answer the open question with "deny"
        //The second tool is always allowed, so only the loop itself can stop it
        let custom = hooks(log, approve:
        { call in
            if call.name == "first"
            {
                log.task?.cancel()
                return .deny
            }
            return .allow
        })
        let task = Task
        {
            try? await Task.sleep(nanoseconds: 50_000_000) //Lets log.task be set first
            await turn("two-tools", log: log, hooks: custom)
        }
        log.task = task
        await task.value
        expectEqual(log.allNotes, ["asked about first"])
        expectEqual(requests().count, 1)
        //Every call needs an answer or the saved chat cannot be sent again
        let saved = log.saved
        expectEqual(saved.map { $0.role }, [.assistant, .tool, .tool])
        expectEqual(saved.dropFirst().map { $0.content }, [ChatRunner.STOPPED_BEFORE, ChatRunner.STOPPED_BEFORE])
        expect(saved.dropFirst().allSatisfy { $0.denied != true }, "a stop is not the user saying no to the tool")
        let next = ChatRequest.messages(systemPrompt: nil, history: [ChatMessage(role: .user, content: "go")] + saved + [ChatMessage(role: .user, content: "carry on")])
        expectEqual(next.compactMap { $0["role"]?.stringValue }, ["user", "assistant", "tool", "tool", "user"])
        expectEqual(next.compactMap { $0["tool_call_id"]?.stringValue }, ["call_first", "call_second"])
    }

    await asyncTest("Chat loop: Stop does not wait for a tool that is still running")
    {
        _ = requests()
        let log = TurnLog()
        let custom = hooks(log, execute:
        { call in
            //Takes five seconds and ignores the stop
            await withCheckedContinuation
            { continuation in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { continuation.resume() }
            }
            return ToolOutcome(text: "late")
        })
        let task = Task { await turn("two-tools", log: log, hooks: custom) }
        let deadline = Date().addingTimeInterval(5)
        while !log.allNotes.contains("ran first"), Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        let stoppedAt = Date()
        task.cancel()
        await task.value
        expect(Date().timeIntervalSince(stoppedAt) < 1, "the turn ended \(Date().timeIntervalSince(stoppedAt)) s after Stop")
        expectEqual(log.allNotes, ["asked about first", "ran first"])
        expectEqual(log.saved.dropFirst().map { $0.content }, [ChatRunner.STOPPED_DURING, ChatRunner.STOPPED_BEFORE])
        expectEqual(requests().count, 1)
    }

    await asyncTest("Chat loop: a stopped turn is told to cancel the tool it was waiting for")
    {
        let cancelled = TurnLog()
        let task = Task
        {
            await ChatRunner.untilStopped
            {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                cancelled.note(Task.isCancelled ? "the work saw the stop" : "the work ran on")
                return 1
            }
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        task.cancel()
        let value = await task.value
        expect(value == nil, "the wait gave up")
        try await Task.sleep(nanoseconds: 200_000_000)
        expectEqual(cancelled.allNotes, ["the work saw the stop"])
        let finished = await ChatRunner.untilStopped { 7 }
        expectEqual(finished, 7)
    }

    await asyncTest("Chat loop: arguments that are not valid JSON never reach the tool, and the model is told")
    {
        _ = requests()
        let log = TurnLog()
        await turn("bad-arguments", log: log)
        expectEqual(log.allNotes, [], "not asked about and not run")
        let saved = log.saved
        expectEqual(saved.map { $0.role }, [.assistant, .tool, .assistant])
        expectEqual(saved[0].toolCalls?.first?.arguments, "{\"path\": \"notes", "shown exactly as the model wrote them")
        expectEqual(saved[1].content, ToolArguments.PROBLEM)
        expect(saved[1].error != nil)
        let sent = requests()
        expectEqual(sent.last?["messages"]?[2]?["content"]?.stringValue, ToolArguments.PROBLEM)
    }

    await asyncTest("Chat loop: a model that only ever calls tools is stopped, and the chat says why")
    {
        _ = requests()
        let log = TurnLog()
        await turn("tools-for-ever", log: log, maxToolRounds: 3)
        expectEqual(requests().count, 3)
        let saved = log.saved
        expectEqual(saved.map { $0.role }, [.assistant, .tool, .assistant, .tool, .assistant, .tool, .assistant])
        expect(saved.last?.error?.contains("3 times") == true, saved.last?.error ?? "no error")
    }

    await asyncTest("Chat loop: the engine dying part of the way through keeps the part that arrived")
    {
        let log = TurnLog()
        await turn("die", log: log)
        let reply = log.saved.first
        expectEqual(log.saved.count, 1)
        expectEqual(reply?.content, "The first half of the reply")
        expect(reply?.error != nil, "the reply is marked as cut short")
        expect(reply?.toolCalls == nil)
        expectEqual(reply?.stats?.contextTokens, 125)
    }

    await asyncTest("Chat loop: the engine's context error becomes a clear message with its numbers")
    {
        let log = TurnLog()
        await turn("overflow", log: log)
        let reply = log.saved.first
        expectEqual(reply?.overflow, ContextOverflow(promptTokens: 9000, contextLength: 8192))
        expect(reply?.error?.contains("9000") == true && reply?.error?.contains("8192") == true, reply?.error ?? "")
        expect(reply?.isEmptyReply == true)
        let inside = TurnLog()
        await turn("error-data", log: inside)
        expectEqual(inside.saved.first?.content, "Some text")
        expectEqual(inside.saved.first?.overflow, ContextOverflow(promptTokens: 9000, contextLength: 8192))
    }

    await asyncTest("Chat loop: error bodies that are not event streams are read")
    {
        let page = TurnLog()
        await turn("html-error", log: page)
        expect(page.saved.first?.error?.contains("HTTP 502") == true && page.saved.first?.error?.contains("Bad Gateway") == true, page.saved.first?.error ?? "")

        let json = TurnLog()
        await turn("json-error", log: json)
        expectEqual(json.saved.first?.error, "model is busy")

        let named = TurnLog()
        await turn("error-event", log: named)
        expectEqual(named.saved.first?.content, "Before the error")
        expectEqual(named.saved.first?.error, "the slot failed")

        let nobody = TurnLog()
        await turn("plain", log: nobody, url: URL(string: "http://127.0.0.1:9")!) //Nothing listens there
        expectEqual(nobody.saved.count, 1)
        expect(nobody.saved.first?.error?.hasPrefix("The engine stopped answering.") == true, nobody.saved.first?.error ?? "")
    }

    await asyncTest("Chat loop: an engine that cannot calculate any more is reported as such, and an ordinary error is not")
    {
        for (scenario, kept) in [("compute-error", ""), ("compute-error-later", "Before the error")]
        {
            let log = TurnLog()
            await turn(scenario, log: log)
            expectEqual(log.saved.count, 1)
            expectEqual(log.saved.first?.content, kept)
            expectEqual(log.saved.first?.error, EngineRecovery.CUT_SHORT)
            expectEqual(log.engineFailures.map { $0.id }, log.saved.map { $0.id }, scenario)
        }
        for scenario in ["plain", "overflow", "error-data", "error-event", "html-error", "json-error", "die"]
        {
            let log = TurnLog()
            await turn(scenario, log: log)
            expect(log.engineFailures.isEmpty, scenario)
        }
    }

    await asyncTest("Chat loop: a whole reply sent as plain JSON is still a reply")
    {
        let log = TurnLog()
        await turn("json-reply", log: log)
        expectEqual(log.saved.first?.content, "all at once")
        expect(log.saved.first?.error == nil)
        expectEqual(log.saved.first?.stats?.stopReason, "Finished")
    }

    await asyncTest("Chat loop: characters and line endings cut between chunks survive, and [DONE] ends the reply")
    {
        let log = TurnLog()
        await turn("split", log: log)
        expectEqual(log.saved.first?.content, "caf\u{e9} na\u{ef}ve")
        expect(log.saved.first?.error == nil)
    }
}

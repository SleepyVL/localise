import Foundation

func runJSONTests()
{
    test("JSON: whole numbers are written without a decimal point")
    {
        let value = JSONValue.object(["id": .number(7), "ratio": .number(0.5)])
        expectEqual(value.text(), "{\"id\":7,\"ratio\":0.5}")
    }

    test("JSON: parse and read nested values")
    {
        let value = JSONValue.parse("{\"a\":{\"b\":[1,true,\"x\",null]}}")
        expectEqual(value?["a"]?["b"]?[0]?.intValue, 1)
        expectEqual(value?["a"]?["b"]?[1]?.boolValue, true)
        expectEqual(value?["a"]?["b"]?[2]?.stringValue, "x")
        expectEqual(value?["a"]?["b"]?[3]?.isNull, true)
        expect(JSONValue.parse("not json") == nil)
    }
}

func runSSETests()
{
    test("SSE: one event per blank line")
    {
        var parser = SSEParser()
        let events = parser.feed(Data("data: one\n\ndata: two\n\n".utf8))
        expectEqual(events.map { $0.data }, ["one", "two"])
    }

    test("SSE: an event cut across chunks is put back together")
    {
        var parser = SSEParser()
        var events = parser.feed(Data("data: {\"te".utf8))
        expectEqual(events.count, 0)
        events += parser.feed(Data("xt\":\"hi\"}\n".utf8))
        expectEqual(events.count, 0, "no blank line yet")
        events += parser.feed(Data("\n".utf8))
        expectEqual(events.map { $0.data }, ["{\"text\":\"hi\"}"])
    }

    test("SSE: CRLF line endings, comments, event names and ids")
    {
        var parser = SSEParser()
        let events = parser.feed(Data(": keep-alive\r\nevent: message\r\nid: 9\r\ndata: hello\r\n\r\n".utf8))
        expectEqual(events, [SSEEvent(event: "message", data: "hello", id: "9")])
    }

    test("SSE: several data lines join with newlines")
    {
        var parser = SSEParser()
        let events = parser.feed(Data("data: a\ndata: b\n\n".utf8))
        expectEqual(events.first?.data, "a\nb")
    }

    test("SSE: a last event with no blank line is returned by finish")
    {
        var parser = SSEParser()
        expectEqual(parser.feed(Data("data: tail".utf8)).count, 0)
        expectEqual(parser.finish()?.data, "tail")
        expect(parser.finish() == nil)
    }

    test("SSE: a multi-byte character split across chunks survives")
    {
        var parser = SSEParser()
        let bytes = Array("data: caf\u{e9}\n\n".utf8)
        var events = parser.feed(Data(bytes[0..<10])) //Cuts the two-byte character in half
        events += parser.feed(Data(bytes[10...]))
        expectEqual(events.first?.data, "caf\u{e9}")
    }

    test("SSE: lines may end with a bare carriage return, and a CR LF pair may be cut between chunks")
    {
        var parser = SSEParser()
        var events = parser.feed(Data("data: one\r\rdata: two\r".utf8))
        events += parser.feed(Data("\n\r".utf8))
        events += parser.feed(Data("\ndata: three\n\n".utf8))
        expectEqual(events.map { $0.data }, ["one", "two", "three"])
    }

    test("SSE: fed one byte at a time, a stream gives the same events as fed whole")
    {
        let text = "\u{FEFF}: hello\r\ndata: {\"t\":\"caf\u{e9} \u{1F600} \u{65e5}\u{672c}\"}\r\n\r\nevent: note\ndata: a\ndata: b\n\ndata: [DONE]\n\n"
        var whole = SSEParser()
        let expected = whole.feed(Data(text.utf8))
        var parser = SSEParser()
        var events: [SSEEvent] = []
        for byte in Array(text.utf8) { events += parser.feed(Data([byte])) }
        expectEqual(events, expected)
        expectEqual(events.map { $0.data }, ["{\"t\":\"caf\u{e9} \u{1F600} \u{65e5}\u{672c}\"}", "a\nb", "[DONE]"])
        expectEqual(events[1].event, "note")
    }

    test("SSE: an error written as its own field is not lost")
    {
        var parser = SSEParser()
        let events = parser.feed(Data("error: {\"message\":\"boom\"}\n\n".utf8))
        expectEqual(events, [SSEEvent(event: "error", data: "{\"message\":\"boom\"}", id: nil)])
    }

    test("SSE: a very long line arriving in small pieces does not slow to a crawl")
    {
        var parser = SSEParser()
        let piece = Data(repeating: 0x61, count: 32 * 1024)
        let started = Date()
        _ = parser.feed(Data("data: ".utf8))
        for _ in 0..<160 { expectEqual(parser.feed(piece).count, 0) } //5 MB with no line end yet
        let events = parser.feed(Data("\n\n".utf8))
        let seconds = Date().timeIntervalSince(started)
        expectEqual(events.first?.data.count, 160 * 32 * 1024)
        expect(seconds < 0.5, "took \(seconds) s")
    }
}

func runChatStreamTests()
{
    test("Speed trace: pieces are counted into samples of pieces a second, and only the last 48 are kept")
    {
        var sampler = SpeedSampler()
        expect(sampler.samples.isEmpty)
        sampler.count()
        sampler.count()
        sampler.tick()
        sampler.tick()
        sampler.count(5)
        sampler.tick()
        expectEqual(sampler.samples, [8, 0, 20])
        for _ in 0..<60 { sampler.count(); sampler.tick() }
        expectEqual(sampler.samples.count, 48)
        expectEqual(sampler.samples.last, 4)
        sampler.count(3)
        sampler.reset()
        sampler.tick()
        expectEqual(sampler.samples, [0], "a reset forgets pieces that were not yet sampled")
    }

    //One streamed chunk, the way llama-server writes it
    func chunk(_ delta: String, finish: String? = nil, extra: String = "") -> JSONValue
    {
        let reason = finish.map { "\"\($0)\"" } ?? "null"
        return JSONValue.parse("{\"choices\":[{\"index\":0,\"delta\":\(delta),\"finish_reason\":\(reason)}]\(extra)}")!
    }

    test("Stream: content pieces add up")
    {
        var accumulator = ChatStreamAccumulator()
        expectEqual(accumulator.apply(chunk("{\"role\":\"assistant\",\"content\":\"Hel\"}")).content, "Hel")
        expectEqual(accumulator.apply(chunk("{\"content\":\"lo\"}")).content, "lo")
        _ = accumulator.apply(chunk("{}", finish: "stop"))
        _ = accumulator.finish()
        expectEqual(accumulator.content, "Hello")
        expectEqual(accumulator.finishReason, "stop")
    }

    test("Stream: reasoning sent separately is kept apart from the answer")
    {
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(chunk("{\"reasoning_content\":\"thinking\"}"))
        _ = accumulator.apply(chunk("{\"content\":\"answer\"}"))
        expectEqual(accumulator.reasoning, "thinking")
        expectEqual(accumulator.content, "answer")
    }

    test("Stream: inline think tags are split out, even when cut across chunks")
    {
        var accumulator = ChatStreamAccumulator()
        for piece in ["<thi", "nk>plan the", " reply</th", "ink>The answer", " is 4."]
        {
            _ = accumulator.apply(chunk("{\"content\":\"\(piece)\"}"))
        }
        _ = accumulator.finish()
        expectEqual(accumulator.reasoning, "plan the reply")
        expectEqual(accumulator.content, "The answer is 4.")
    }

    test("Stream: text that only looks like the start of a tag is not lost")
    {
        var splitter = ThinkSplitter()
        var content = splitter.feed("a < b and <th").content
        content += splitter.feed("ree> tags").content
        content += splitter.finish().content
        expectEqual(content, "a < b and <three> tags")
    }

    test("Stream: tool call fragments are joined by index")
    {
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"stub__add\",\"arguments\":\"\"}}]}"))
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"{\\\"a\\\":2,\"}}]}"))
        let change = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"b\\\":3}\"}}]}"))
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":1,\"function\":{\"name\":\"other\",\"arguments\":\"{}\"}}]}", finish: "tool_calls"))
        _ = accumulator.finish()
        expect(change.toolCallsChanged)
        expectEqual(accumulator.toolCalls.count, 2)
        expectEqual(accumulator.toolCalls[0], ToolCall(id: "call_1", name: "stub__add", arguments: "{\"a\":2,\"b\":3}"))
        expectEqual(accumulator.toolCalls[1].name, "other")
        expect(!accumulator.toolCalls[1].id.isEmpty, "a missing id is filled in")
    }

    test("Stream: drafting figures are read when the engine drafts, and left out when it does not")
    {
        var plain = ChatStreamAccumulator()
        _ = plain.apply(chunk("{\"content\":\"x\"}", finish: "stop", extra: ",\"timings\":{\"prompt_n\":12,\"predicted_n\":40,\"predicted_per_second\":50.0}"))
        expect(plain.stats(stoppedByUser: false)?.draftTokens == nil && plain.stats(stoppedByUser: false)?.draftsKeptPercent == nil, "no drafting, no figure")

        var drafted = ChatStreamAccumulator()
        let timings = ",\"timings\":{\"prompt_n\":12,\"predicted_n\":300,\"predicted_per_second\":14.2,\"draft_n\":240,\"draft_n_accepted\":163}"
        _ = drafted.apply(chunk("{\"content\":\"x\"}", finish: "stop", extra: timings))
        let stats = drafted.stats(stoppedByUser: false)
        expectEqual(drafted.timings?.draftTokens, 240)
        expectEqual(stats?.draftTokens, 240)
        expectEqual(stats?.draftAccepted, 163)
        expectEqual(stats?.draftsKeptPercent, 68)

        expectEqual(ServerTimings.decode(JSONValue.parse("{\"draft_n\":10,\"draft_n_accepted\":25}"))?.draftAccepted, 10)
        expectEqual(ServerTimings.decode(JSONValue.parse("{\"draft_n\":-4,\"draft_n_accepted\":2}"))?.draftTokens, 0)
        expectEqual(MessageStats(draftTokens: 3, draftAccepted: 0).draftsKeptPercent, 0)
        expectEqual(MessageStats(draftTokens: 0, draftAccepted: 0).draftsKeptPercent, nil)

        //Replies saved by older versions must still load
        let saved = try JSONEncoder().encode(stats)
        expectEqual(try JSONDecoder().decode(MessageStats.self, from: saved).draftsKeptPercent, 68)
        let old = Data("{\"tokensPerSecond\":50,\"timeToFirstTokenMS\":80,\"predictedTokens\":3,\"promptTokens\":9,\"stopReason\":\"Finished\"}".utf8)
        let before = try JSONDecoder().decode(MessageStats.self, from: old)
        expect(before.draftTokens == nil && before.draftsKeptPercent == nil)
    }

    test("Stream: speed figures come from the server's own timings")
    {
        var accumulator = ChatStreamAccumulator()
        let timings = ",\"timings\":{\"prompt_n\":12,\"prompt_ms\":85.5,\"predicted_n\":40,\"predicted_ms\":800.0,\"predicted_per_second\":50.0}"
        _ = accumulator.apply(chunk("{\"content\":\"x\"}", finish: "stop", extra: timings))
        let stats = accumulator.stats(stoppedByUser: false)
        expectEqual(stats?.tokensPerSecond, 50.0)
        expectEqual(stats?.timeToFirstTokenMS, 85.5)
        expectEqual(stats?.predictedTokens, 40)
        expectEqual(stats?.promptTokens, 12)
        expectEqual(stats?.stopReason, "Finished")
        expectEqual(accumulator.stats(stoppedByUser: true)?.stopReason, "Stopped")
    }

    test("Stream: a server error is reported")
    {
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(JSONValue.parse("{\"error\":{\"message\":\"the slot failed\",\"code\":500}}")!)
        expectEqual(accumulator.errorMessage, "the slot failed")
        expectEqual(accumulator.error, .server("the slot failed"))
    }

    test("Stream: the context count is the cached prompt, the new prompt and the reply together")
    {
        var accumulator = ChatStreamAccumulator()
        let timings = ",\"timings\":{\"cache_n\":3000,\"prompt_n\":25,\"prompt_ms\":10.0,\"predicted_n\":75,\"predicted_ms\":800.0,\"predicted_per_second\":93.7}"
        _ = accumulator.apply(chunk("{\"content\":\"x\"}", finish: "stop", extra: timings))
        expectEqual(accumulator.timings?.contextTokens, 3100)
        let stats = accumulator.stats(stoppedByUser: false)
        expectEqual(stats?.cachedTokens, 3000)
        expectEqual(stats?.contextTokens, 3100)
        //An older chat has no cached count, so nothing is guessed
        expect(MessageStats(predictedTokens: 75, promptTokens: 25).contextTokens == nil)
    }

    test("Stream: stopping for length says whether it was the asked-for limit or a full context")
    {
        var accumulator = ChatStreamAccumulator()
        let timings = ",\"timings\":{\"cache_n\":0,\"prompt_n\":36,\"prompt_ms\":10.0,\"predicted_n\":732,\"predicted_ms\":800.0,\"predicted_per_second\":93.7}"
        _ = accumulator.apply(chunk("{\"content\":\"x\"}", finish: "length", extra: timings))
        expectEqual(accumulator.stats(stoppedByUser: false)?.stopReason, "Context full")
        expectEqual(accumulator.stats(stoppedByUser: false)?.stoppedForContext, true)
        expectEqual(accumulator.stats(stoppedByUser: false, maxTokens: 732)?.stopReason, "Token limit reached")
        expectEqual(accumulator.stats(stoppedByUser: false, maxTokens: 4000)?.stopReason, "Context full")
    }

    test("Stream: a tool call index from the engine is checked before it is used")
    {
        var accumulator = ChatStreamAccumulator()
        for index in ["-1", "64", "1e300", "-1e300", "0.5", "\"0\"", "null"]
        {
            _ = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":\(index),\"function\":{\"name\":\"x\",\"arguments\":\"\"}}]}"))
        }
        expectEqual(accumulator.toolCalls.count, 0, "none of those is a usable index")
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"index\":2,\"id\":\"c\",\"function\":{\"name\":\"third\",\"arguments\":\"{}\"}}]}"))
        _ = accumulator.finish()
        expectEqual(accumulator.toolCalls.map { $0.name }, ["third"], "the gaps an index skipped are not calls")
        _ = accumulator.apply(JSONValue.parse("{\"timings\":{\"cache_n\":1e300,\"prompt_n\":-5,\"predicted_n\":2.5}}")!)
        expectEqual(accumulator.timings?.cachedTokens, 0)
        expectEqual(accumulator.timings?.promptTokens, 0)
    }

    test("Stream: tool calls without an index, with whole-object arguments and with shared ids")
    {
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"id\":\"same\",\"function\":{\"name\":\"one\",\"arguments\":\"{\\\"a\\\":\"}}]}"))
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"function\":{\"arguments\":\"1}\"}}]}"))
        _ = accumulator.apply(chunk("{\"tool_calls\":[{\"id\":\"same\",\"function\":{\"name\":\"two\",\"arguments\":{\"b\":2}}}]}"))
        _ = accumulator.finish()
        expectEqual(accumulator.toolCalls.count, 2)
        expectEqual(accumulator.toolCalls[0].arguments, "{\"a\":1}")
        expectEqual(accumulator.toolCalls[1].arguments, "{\"b\":2}")
        expect(accumulator.toolCalls[0].id != accumulator.toolCalls[1].id, "two calls never share an id")
    }

    test("Stream: a reply that was not streamed is read from its message")
    {
        var accumulator = ChatStreamAccumulator()
        let whole = "{\"choices\":[{\"index\":0,\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"<think>hm</think>all at once\"}}]}"
        _ = accumulator.apply(JSONValue.parse(whole)!)
        _ = accumulator.finish()
        expectEqual(accumulator.content, "all at once")
        expectEqual(accumulator.reasoning, "hm")
    }

    test("Errors: the engine's context error is recognised, with its numbers")
    {
        let body = "{\"error\":{\"code\":400,\"message\":\"request (3009 tokens) exceeds the available context size (2048 tokens), try increasing it\",\"type\":\"exceed_context_size_error\",\"n_prompt_tokens\":3009,\"n_ctx\":2048}}"
        let error = ChatError.decode(status: 400, body: Data(body.utf8))
        expectEqual(error, .contextExceeded(promptTokens: 3009, contextLength: 2048))
        expectEqual(error.overflow, ContextOverflow(promptTokens: 3009, contextLength: 2048))
        expect(error.errorDescription?.contains("3009") == true && error.errorDescription?.contains("2048") == true)
        var accumulator = ChatStreamAccumulator()
        _ = accumulator.apply(JSONValue.parse(body)!)
        expectEqual(accumulator.error, .contextExceeded(promptTokens: 3009, contextLength: 2048))
        //An older engine only says it in words
        let words = ChatError.decode(status: 500, body: Data("{\"error\":{\"message\":\"the request exceeds the available context size\"}}".utf8))
        expectEqual(words, .contextExceeded(promptTokens: 0, contextLength: 0))
    }

    test("Errors: bodies that are not JSON are shown as they are, shortened")
    {
        let page = ChatError.decode(status: 502, body: Data("<html><body>Bad Gateway</body></html>".utf8))
        expectEqual(page, .http(502, "<html><body>Bad Gateway</body></html>"))
        let long = ChatError.decode(status: 500, body: Data(String(repeating: "x", count: 5000).utf8))
        if case .http(_, let text) = long { expectEqual(text.count, 600) } else { expect(false, "not an http error") }
        expectEqual(ChatError.decode(status: 503, body: Data("{\"error\":{\"message\":\"Loading model\",\"code\":503}}".utf8)), .http(503, "Loading model"))
        expectEqual(ChatError.decode(status: 500, body: Data()), .http(500, ""))
    }

    test("Tools: arguments are a JSON object or the tool is not run")
    {
        expectEqual(ToolArguments.parse("{\"a\":1}"), .object(["a": .number(1)]))
        expectEqual(ToolArguments.parse(""), .object([:]), "nothing at all means no arguments")
        expectEqual(ToolArguments.parse("  \n"), .object([:]))
        expect(ToolArguments.parse("{\"path\": \"notes") == nil, "cut off part of the way through")
        expect(ToolArguments.parse("[1,2]") == nil, "a list is not arguments")
        expect(ToolArguments.parse("\"text\"") == nil)
        expect(ToolArguments.parse("not json") == nil)
    }
}

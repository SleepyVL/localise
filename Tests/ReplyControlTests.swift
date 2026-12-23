import Foundation

func runReplyControlTests()
{
    let history = [ChatMessage(role: .user, content: "Hi")]
    func sent(_ sampling: SamplingSettings = SamplingSettings(), _ format: ReplyFormat? = nil, tools: [ToolSpec] = [], extra: [String: JSONValue] = [:]) -> JSONValue?
    {
        JSONValue.parse(ChatRequest.body(systemPrompt: nil, history: history, tools: tools, sampling: sampling, format: format, extra: extra))
    }
    func problem(_ schema: String) -> String? { ReplyFormat(schema: schema).check?.problem }

    test("Reply controls: a value outside what the engine takes is brought inside, and what is no number is not sent")
    {
        //The engine refuses a repeat penalty of 0
        let wild = sent(SamplingSettings(temperature: 900, topP: -3, topK: -5, minP: 7, repeatPenalty: 0))
        expectEqual(wild?["temperature"], .number(2))
        expectEqual(wild?["top_p"], .number(0))
        expectEqual(wild?["top_k"], .number(0))
        expectEqual(wild?["min_p"], .number(1))
        expectEqual(wild?["repeat_penalty"], .number(0.5))
        expectEqual(sent(SamplingSettings(topK: Int.max))?["top_k"], .number(1000))
        let none = sent(SamplingSettings(temperature: .nan, topP: .nan, minP: .nan, repeatPenalty: .nan))
        expect(none?["messages"] != nil, "a value that is no number must not cost the whole request")
        expect(none?["temperature"] == nil && none?["top_p"] == nil && none?["min_p"] == nil && none?["repeat_penalty"] == nil)
        expectEqual(sent(SamplingSettings(temperature: .infinity))?["temperature"], .number(2))
        let off = sent(SamplingSettings(topP: 1, topK: 0, minP: 0, repeatPenalty: 1))
        expect(off?["top_p"] == .number(1) && off?["top_k"] == .number(0) && off?["min_p"] == .number(0) && off?["repeat_penalty"] == .number(1))
    }

    test("Reply controls: each one can be read and changed by its key, and a model keeps them")
    {
        var sampling = SamplingSettings()
        for (index, key) in SamplingKey.allCases.enumerated()
        {
            expect(sampling[key] == nil)
            sampling[key] = key == .topK ? 7 : 0.5 + Double(index) / 10
        }
        expectEqual(sampling, SamplingSettings(temperature: 0.5, topP: 0.6, topK: 7, minP: 0.8, repeatPenalty: 0.9))
        sampling[.topK] = 1e300
        expectEqual(sampling.topK, 1000)
        sampling[.topK] = .nan
        expect(sampling.topK == nil)
        var model = ModelSettings()
        model.contextLength = 4096
        model.sampling = sampling
        expect(model.contextLength == 4096 && model.minP == 0.8 && model.sampling == sampling)
        model.sampling = SamplingSettings()
        expectEqual(model.withoutLoadChoices, ModelSettings())
    }

    test("JSON only: the schema goes out as typed, with its fields in their order, and the body is still one piece of JSON")
    {
        let schema = "\u{FEFF}{ \"type\": \"object\",\n  \"properties\": { \"zebra\": {\"type\": \"string\", \"description\": \"a  b \\\" { \"},\n\t\"apple\": {\"type\":\"integer\"} } }\n"
        let format = ReplyFormat(schema: schema)
        expect(format.check?.problem == nil, format.check?.problem ?? "")
        let data = ChatRequest.body(systemPrompt: nil, history: history, tools: [], sampling: SamplingSettings(), format: format)
        let body = String(decoding: data, as: UTF8.self)
        expect(body.hasSuffix("\"response_format\":{\"json_schema\":{\"name\":\"reply\",\"schema\":{\"type\":\"object\",\"properties\":{\"zebra\":{\"type\":\"string\",\"description\":\"a  b \\\" { \"},\"apple\":{\"type\":\"integer\"}}}},\"type\":\"json_schema\"}}"), body)
        expectEqual(JSONValue.parse(data)?["response_format"]?["json_schema"]?["schema"], JSONValue.parse(schema.replacingOccurrences(of: "\u{FEFF}", with: "")))
        expectEqual(JSONValue.parse(data)?["messages"]?.arrayValue?.count, 1)
        //The older engine needs "any object" spelt out
        for empty in [nil, "", " \n ", "{}", "{ }"] as [String?]
        {
            expectEqual(sent(SamplingSettings(), ReplyFormat(schema: empty))?["response_format"]?["json_schema"]?["schema"], .object(["type": .string("object")]))
            expect(ReplyFormat(schema: empty).check == nil)
        }
        expectEqual(sent(SamplingSettings(), ReplyFormat(), extra: ["response_format": .string("text")])?["response_format"]?["type"], .string("json_schema"))
    }

    test("JSON only: tools stay behind, because the engine refuses the two together")
    {
        let tool = ToolSpec(name: "a", description: "first", parameters: .object([:]))
        expect(sent(SamplingSettings(), nil, tools: [tool])?["tools"] != nil)
        expect(sent(SamplingSettings(), ReplyFormat(), tools: [tool])?["tools"] == nil)
        let thinking: [String: JSONValue] = ["reasoning_budget_tokens": .number(100)]
        expectEqual(sent(SamplingSettings(), ReplyFormat(), extra: thinking)?["reasoning_budget_tokens"], .number(100), "thinking goes on as before")
    }

    test("JSON only: a schema that is not JSON is caught, with the line")
    {
        expect(problem("{\n\"type\": \"object\",\n\"properties\": {,}\n}")?.contains("near line 3") == true, problem("{\n\"type\": \"object\",\n\"properties\": {,}\n}") ?? "none")
        for broken in ["{", "name, age", "{\"type\": \"object\",}", "{'type': 'object'}", "{\"type\": \"object\"} {}", "//hello\n{}"]
        {
            expect(problem(broken)?.hasPrefix("This is not JSON") == true, "\(broken): \(problem(broken) ?? "none")")
        }
        expect(problem("{\u{201C}type\u{201D}: \"object\"}")?.contains("curly quotes") == true)
        for other in ["[1]", "\"object\"", "true", "7", "null"]
        {
            expect(problem(other)?.contains("starts with {") == true, "the engine would drop \(other) without a word")
        }
        expect(problem("{\"name\": \"Ann\", \"age\": 3}")?.contains("not a schema") == true, "an example would let anything through")
        expect(problem("{\"enum\": [\"" + String(repeating: "a", count: 60_000) + "\"]}")?.contains("longer than") == true)
    }

    test("Strict JSON: what is whole passes, and what the engine's reader refuses does not")
    {
        for good in ["{}", "[]", " [1, -0.5e+3, 0, 10E2, \"a\\u00e9\\ud83d\\ude00\\n\", true, false, null, {\"\": [[]]}] ", "\"\u{1F600}\"", "0"]
        {
            expect(StrictJSON.mistake(in: good) == nil, good)
        }
        for bad in ["", " ", "{\"a\":1,}", "[1,]", "[,1]", "{a:1}", "{\"a\" 1}", "{\"a\":}", "01", "1.", ".5", "+1", "1e", "-", "tru", "NaN", "[1 2]", "\"a\nb\"", "\"\\x\"", "\"\\u12\"", "\"\\ud800\"", "\"a", "[", "{} {}", "'a'", "/**/1"]
        {
            expect(StrictJSON.mistake(in: bad) != nil, bad)
        }
        expectEqual(StrictJSON.mistake(in: "[1,\n2,\n]"), 7)
        expect(StrictJSON.mistake(in: String(repeating: "[", count: 100_000)) != nil, "a very deep one ends the reading, not the app")
    }

    test("JSON only: what the engine would refuse is said in plain words, and where it is")
    {
        func field(_ schema: String) -> String { "{\"type\":\"object\",\"properties\":{\"age\":\(schema)}}" }
        for (schema, words) in [
            ("{\"type\":\"String\"}", "In age: \"String\" is not a type"), ("\"string\"", "In age: A schema was expected"), ("false", "A schema was expected"),
            ("{\"type\":[]}", "empty list"), ("{\"type\":7}", "has to be text"), ("{\"enum\":[]}", "something in it"), ("{\"anyOf\":[]}", "a list of schemas"),
            ("{\"type\":\"object\",\"properties\":[\"a\"]}", "a name and a schema"), ("{\"type\":\"object\",\"additionalProperties\":3}", "true, false or a schema"),
            ("{\"type\":\"string\",\"pattern\":\"^(a$\"}", "not a valid one"), ("{\"type\":\"string\",\"pattern\":3}", "has to be text"),
            ("{\"type\":\"string\",\"minLength\":3000}", "1999 at most"), ("{\"type\":\"string\",\"minLength\":9,\"maxLength\":3}", "nothing would fit"), ("true", "{} means the same"), ("{\"type\":\"string\",\"maxLength\":-1}", "whole number"), ("{\"type\":\"string\",\"minLength\":1.5}", "whole number"),
            ("{\"type\":\"array\",\"items\":{\"type\":\"nope\"}}", "In age, items"), ("{\"type\":\"array\",\"minItems\":5,\"maxItems\":2}", "nothing would fit"),
            ("{\"type\":\"integer\",\"minimum\":9,\"maximum\":3}", "no number would fit"), ("{\"type\":\"integer\",\"minimum\":\"1\"}", "has to be a number"),
            ("{\"$ref\":\"#/nope\"}", "not in the schema"), ("{\"$ref\":\"#\"}", "starting with #/"), ("{\"$ref\":\"https://example.com\"}", "starting with #/")]
        {
            expect(problem(field(schema))?.contains(words) == true, "\(schema): \(problem(field(schema)) ?? "no problem")")
        }
        expect(problem("{\"type\":\"json_schema\",\"json_schema\":{}}")?.contains("not a type") == true)
        var deep = "{\"type\":\"string\"}"
        for _ in 0..<140 { deep = "{\"type\":\"object\",\"properties\":{\"a\":\(deep)}}" }
        expect(problem(deep)?.contains("levels deep") == true)
    }

    test("JSON only: a good schema passes, one that points to itself included, and what the engine passes over is named")
    {
        for good in ["{\"type\":\"object\",\"properties\":{\"zebra\":{\"enum\":[\"yes\",\"no\"]},\"n\":{\"type\":[\"integer\",\"null\"],\"minimum\":1}},\"required\":[\"zebra\"]}",
                     "{\"$defs\":{\"n\":{\"type\":\"object\",\"properties\":{\"k\":{\"$ref\":\"#/$defs/n\"},\"v\":{\"type\":\"boolean\"}}}},\"$ref\":\"#/$defs/n\"}",
                     "{\"anyOf\":[{\"type\":\"null\"},{\"const\":3}]}", "{\"type\":\"string\",\"maxLength\":100000,\"pattern\":\"^[a-z]+$\"}", "{\"type\":\"array\",\"items\":{}}",
                     "{\"allOf\":[{\"type\":\"object\",\"properties\":{\"a\":{\"type\":\"boolean\"}}}]}", "{\"type\":\"object\",\"properties\":{\"x\":{}, \"type\":{\"type\":\"string\"}}}"]
        {
            let check = ReplyFormat(schema: good).check
            expect(check?.problem == nil && check?.notKept == [], "\(good): \(check?.problem ?? "") \(check?.notKept ?? [])")
        }
        let loose = ReplyFormat(schema: "{\"type\":\"object\",\"minProperties\":2,\"properties\":{\"a\":{\"type\":\"number\",\"maximum\":3},\"b\":{\"type\":\"string\",\"pattern\":\"abc\"},\"c\":{\"type\":\"string\",\"format\":\"email\"}}}").check
        expect(loose?.problem == nil)
        expectEqual(loose?.notKept, ["a pattern without ^ and $ round it", "maximum on a number", "minProperties", "the format email"])
    }

    test("JSON only: a finished reply is looked at, and one that is not JSON says so")
    {
        var reply = ChatMessage(role: .assistant, content: "{\n  \"a_b_c\": 1\n}")
        expectEqual(reply.shownText, reply.content, "an ordinary reply is drawn as it is")
        reply.isJSON = true
        expectEqual(MarkdownParser.blocks(reply.shownText), [MarkdownBlock.code(language: "json", text: "{\n  \"a_b_c\": 1\n}")])
        expect(reply.notJSONNote == nil)
        reply.content = "{\"a\": "
        reply.isJSON = false
        reply.stats = MessageStats(stopReason: MessageStats.CONTEXT_FULL)
        expect(reply.notJSONNote?.contains("cut short") == true)
        reply.content = "Sure, here it is"
        reply.stats = MessageStats(stopReason: "Finished")
        expect(reply.notJSONNote?.contains("no way to hold this model") == true && reply.shownText == reply.content)
        reply.error = "The engine went away."
        expect(reply.notJSONNote == nil, "one reason is enough")
        expect(ReplyFormat.isJSON("{\"a\":[1,null]}") && ReplyFormat.isJSON(" true ") && !ReplyFormat.isJSON("{\"a\":") && !ReplyFormat.isJSON(""))
    }

    test("JSON only: what the engine says of a schema is passed on in plain words")
    {
        for words in ["JSON schema error at #/properties/a: enum must be a non-empty array", "JSON schema conversion failed:\nUnrecognized schema: {}",
                      "Failed to initialize samplers: failed to parse grammar", "got exception: Unexpected empty grammar stack after accepting piece: @ (31)"]
        {
            let error = ChatError.decode(status: 400, body: JSONValue.object(["error": .object(["code": .number(400), "message": .string(words)])]).data())
            expect(error.errorDescription?.hasPrefix("The engine could not use the schema for JSON only") == true, error.errorDescription ?? "")
        }
        expectEqual(ChatError.decode(status: 400, body: Data("{\"error\":{\"message\":\"no\"}}".utf8)), .http(400, "no"))
    }

    test("JSON only: a chat keeps its format and its own values, and one saved before there were any still opens")
    {
        var chat = Conversation()
        chat.replyFormat = ReplyFormat(schema: "{ not finished")
        chat.sampling = SamplingSettings(topK: 5)
        let back = try? JSONDecoder().decode(Conversation.self, from: JSONEncoder().encode(chat))
        expect(back?.replyFormat == chat.replyFormat && back?.sampling == chat.sampling, "a schema that is not finished is kept as it is")
        let plain = String(decoding: (try? JSONEncoder().encode(Conversation())) ?? Data(), as: UTF8.self)
        expect(!plain.contains("replyFormat") && !plain.contains("sampling") && !plain.contains("isJSON"))
    }
}

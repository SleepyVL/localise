import Foundation

//nil is not sent, so the model file's own defaults apply
struct SamplingSettings: Codable, Equatable
{
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repeatPenalty: Double?
    var maxTokens: Int?

    static func chosen(chat: SamplingSettings? = nil, model: ModelSettings, app: AppSettings) -> SamplingSettings
    {
        let untouched = AppSettings()
        var sampling = SamplingSettings()
        sampling.temperature = chat?.temperature ?? model.temperature ?? (app.temperature != untouched.temperature ? app.temperature : nil)
        sampling.topP = chat?.topP ?? model.topP ?? (app.topP != untouched.topP ? app.topP : nil)
        sampling.topK = chat?.topK ?? model.topK
        sampling.minP = chat?.minP ?? model.minP
        sampling.repeatPenalty = chat?.repeatPenalty ?? model.repeatPenalty
        return sampling
    }
}

enum SamplingKey: String, CaseIterable, Identifiable
{
    case temperature, topP, topK, minP, repeatPenalty

    var id: String { rawValue }

    var range: ClosedRange<Double>
    {
        switch self
        {
        case .temperature: return 0...2
        case .topP, .minP: return 0...1
        case .topK: return 0...1000
        case .repeatPenalty: return 0.5...2 //The engine refuses 0
        }
    }

    func within(_ value: Double?) -> Double?
    {
        guard let value, !value.isNaN else { return nil }
        let inside = min(max(value, range.lowerBound), range.upperBound)
        return self == .topK ? inside.rounded() : inside
    }
}

extension SamplingSettings
{
    subscript(key: SamplingKey) -> Double?
    {
        get
        {
            switch key
            {
            case .temperature: return temperature
            case .topP: return topP
            case .topK: return topK.map { Double($0) }
            case .minP: return minP
            case .repeatPenalty: return repeatPenalty
            }
        }
        set
        {
            switch key
            {
            case .temperature: temperature = newValue
            case .topP: topP = newValue
            case .topK: topK = SamplingKey.topK.within(newValue).map { Int($0) }
            case .minP: minP = newValue
            case .repeatPenalty: repeatPenalty = newValue
            }
        }
    }
}

struct ReplyFormat: Codable, Equatable
{
    var schema: String? //nil is any JSON object
}

struct SamplingDefaults: Equatable
{
    var modelID = ""
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repeatPenalty: Double?

    subscript(key: SamplingKey) -> Double?
    {
        SamplingSettings(temperature: temperature, topP: topP, topK: topK, minP: minP, repeatPenalty: repeatPenalty)[key]
    }

    static func decode(props: JSONValue?, modelID: String) -> SamplingDefaults?
    {
        guard let params = props?["default_generation_settings"]?["params"], params.objectValue != nil else { return nil }
        //The engine uses single precision, so 0.8 arrives as 0.800000011920929
        func tidy(_ value: Double?) -> Double?
        {
            guard let value, value.isFinite else { return nil }
            return (value * 1000).rounded() / 1000
        }
        return SamplingDefaults(modelID: modelID, temperature: tidy(params["temperature"]?.doubleValue), topP: tidy(params["top_p"]?.doubleValue),
                                topK: params["top_k"]?.wholeNumber.map { max($0, 0) }, minP: tidy(params["min_p"]?.doubleValue),
                                repeatPenalty: tidy(params["repeat_penalty"]?.doubleValue))
    }
}

struct SpeedSampler: Equatable
{
    static let INTERVAL = 0.25 //Seconds between samples
    static let KEPT = 48

    private(set) var samples: [Double] = []
    private var pieces = 0

    mutating func count(_ more: Int = 1)
    {
        pieces += more
    }

    mutating func tick()
    {
        samples.append(Double(pieces) / SpeedSampler.INTERVAL)
        if samples.count > SpeedSampler.KEPT { samples.removeFirst(samples.count - SpeedSampler.KEPT) }
        pieces = 0
    }

    mutating func reset()
    {
        samples = []
        pieces = 0
    }
}

struct ToolSpec: Equatable
{
    var name: String
    var description: String
    var parameters: JSONValue
}

extension JSONValue
{
    //nil for anything too big or not whole, so a bad number cannot crash the app
    var wholeNumber: Int?
    {
        guard case .number(let value) = self, value.isFinite, abs(value) < 9_007_199_254_740_992 else { return nil }
        return Int(exactly: value)
    }
}

extension ChatMessage
{
    var noAnswerNote: String?
    {
        guard role == .assistant, isEmptyReply, error == nil else { return nil }
        let thought = !(reasoning ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch stats?.stopReason
        {
        case MessageStats.TOKEN_LIMIT:
            return thought ? "The model ran out of tokens while it was still thinking, so there is no answer. Raise the token limit, or ask again."
                           : "The token limit was reached before the model wrote anything."
        case MessageStats.CONTEXT_FULL:
            return thought ? "The context filled up while the model was still thinking, so there is no answer."
                           : "The context filled up before the model wrote anything."
        case MessageStats.STOPPED:
            return thought ? "Stopped while the model was still thinking, so there is no answer." : "Stopped before the model wrote anything."
        default:
            return thought ? "The model finished thinking without writing an answer." : "The model sent back an empty reply."
        }
    }
}

struct ServerTimings: Equatable
{
    var cachedTokens = 0 //Prompt tokens reused from the turn before
    var promptTokens = 0
    var promptMS = 0.0
    var predictedTokens = 0
    var predictedMS = 0.0
    var predictedPerSecond = 0.0
    var draftTokens = 0 //Tokens guessed ahead by drafting
    var draftAccepted = 0

    var contextTokens: Int { cachedTokens + promptTokens + predictedTokens }

    static func decode(_ json: JSONValue?) -> ServerTimings?
    {
        guard let json, json.objectValue != nil else { return nil }
        var timings = ServerTimings()
        timings.cachedTokens = max(json["cache_n"]?.wholeNumber ?? 0, 0)
        timings.promptTokens = max(json["prompt_n"]?.wholeNumber ?? 0, 0)
        timings.promptMS = json["prompt_ms"]?.doubleValue ?? 0
        timings.predictedTokens = max(json["predicted_n"]?.wholeNumber ?? 0, 0)
        timings.predictedMS = json["predicted_ms"]?.doubleValue ?? 0
        timings.predictedPerSecond = json["predicted_per_second"]?.doubleValue ?? 0
        timings.draftTokens = max(json["draft_n"]?.wholeNumber ?? 0, 0)
        timings.draftAccepted = min(max(json["draft_n_accepted"]?.wholeNumber ?? 0, 0), timings.draftTokens)
        return timings
    }
}

enum ToolArguments
{
    static func parse(_ text: String) -> JSONValue?
    {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .object([:]) }
        guard let value = JSONValue.parse(trimmed), value.objectValue != nil else { return nil }
        return value
    }

    static let PROBLEM = "The tool was not run: its arguments were not a valid JSON object. Write the arguments again as one complete JSON object."
}

enum ChatRequest
{
    static let NOT_RUN = "This tool was not run."

    //The cut must be the same every time, or the engine's cache of earlier turns stops matching
    static func limited(_ text: String, to limit: Int?) -> String
    {
        guard let limit, limit > 0, text.count > limit else { return text }
        var body = Substring(text)
        var note = ""
        if text.hasSuffix("]"), let open = text.range(of: "\n[", options: .backwards),
           text.distance(from: open.lowerBound, to: text.endIndex) <= END_NOTE_LIMIT
        {
            var start = open.lowerBound
            while start > text.startIndex, text[text.index(before: start)] == "\n" { start = text.index(before: start) }
            body = text[..<start]
            note = String(text[start...])
        }
        let room = max(limit - note.count, 0)
        return String(body.prefix(room)) + "\n[cut here: \(body.count - room) more characters did not fit in the context]" + note
    }

    static let END_NOTE_LIMIT = 400 //Characters

    //llama-server refuses a request with a picture when the model cannot see
    static func pictureNote(_ count: Int, missing: Bool = false) -> String
    {
        let what = count == 1 ? "picture" : "\(count) pictures"
        return missing ? "[\(what) no longer on this Mac]" : "[\(what) not shown to this model]"
    }

    //Pictures go before the text, the order the models were taught in
    static func content(of message: ChatMessage, address: ((ChatPicture) -> String?)?) -> JSONValue
    {
        let pictures = message.pictures ?? []
        if pictures.isEmpty { return .string(message.content) }
        let sent = address.map { pictures.compactMap($0) } ?? []
        var text = message.content
        if sent.count < pictures.count
        {
            text += (text.isEmpty ? "" : "\n\n") + pictureNote(pictures.count - sent.count, missing: address != nil)
        }
        if sent.isEmpty { return .string(text) }
        var parts: [JSONValue] = sent.map { .object(["type": .string("image_url"), "image_url": .object(["url": .string($0)])]) }
        if !text.isEmpty { parts.append(.object(["type": .string("text"), "text": .string(text)])) }
        return .array(parts)
    }

    static func joined(_ first: JSONValue, _ second: JSONValue) -> JSONValue
    {
        if case .string(let earlier) = first, case .string(let later) = second { return .string(earlier + "\n\n" + later) }
        func parts(_ content: JSONValue) -> [JSONValue]
        {
            if case .string(let text) = content { return text.isEmpty ? [] : [.object(["type": .string("text"), "text": .string(text)])] }
            return content.arrayValue ?? []
        }
        return .array(parts(first) + parts(second))
    }

    //Earlier messages must always come out the same, so the engine can reuse its work
    static func messages(systemPrompt: String?, history: [ChatMessage], toolResultLimit: Int? = nil, address: ((ChatPicture) -> String?)? = nil) -> [JSONValue]
    {
        var result: [JSONValue] = []
        var lastWasUser = false
        var unanswered: [ToolCall] = []

        //Some models' templates refuse a chat where a tool call has no result
        func answerLeftovers()
        {
            for call in unanswered
            {
                result.append(.object(["role": .string("tool"), "content": .string(NOT_RUN),
                                       "tool_call_id": .string(call.id), "name": .string(call.name)]))
            }
            unanswered = []
        }

        if let systemPrompt, !systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            result.append(.object(["role": .string("system"), "content": .string(systemPrompt)]))
        }
        for message in history
        {
            switch message.role
            {
            case .tool:
                guard let position = unanswered.firstIndex(where: { $0.id == message.toolCallID }) else { continue }
                let call = unanswered.remove(at: position)
                result.append(.object(["role": .string("tool"), "content": .string(limited(message.content, to: toolResultLimit)),
                                       "tool_call_id": .string(call.id), "name": .string(message.toolName ?? call.name)]))
                lastWasUser = false

            case .assistant:
                if message.isEmptyReply { continue }
                answerLeftovers()
                var object: [String: JSONValue] = ["role": .string("assistant"), "content": .string(message.content)]
                if let reasoning = message.reasoning, !reasoning.isEmpty { object["reasoning_content"] = .string(reasoning) }
                if let calls = message.toolCalls, !calls.isEmpty
                {
                    object["tool_calls"] = .array(calls.map
                    {
                        .object(["id": .string($0.id), "type": .string("function"),
                                 "function": .object(["name": .string($0.name), "arguments": .string($0.arguments)])])
                    })
                    unanswered = calls
                }
                result.append(.object(object))
                lastWasUser = false

            case .user, .system:
                answerLeftovers()
                //Some templates insist on taking turns, so two user messages in a row go as one
                let content = content(of: message, address: address)
                if message.role == .user, lastWasUser, case .object(var previous)? = result.last, let earlier = previous["content"]
                {
                    previous["content"] = joined(earlier, content)
                    result[result.count - 1] = .object(previous)
                    continue
                }
                result.append(.object(["role": .string(message.role.rawValue), "content": content]))
                lastWasUser = message.role == .user
            }
        }
        answerLeftovers()
        return result
    }

    //Opens with the same system prompt and tools as a real first message, so they are already read
    static func warmUp(systemPrompt: String?, tools: [ToolSpec], extra: [String: JSONValue] = [:]) -> Data
    {
        body(systemPrompt: systemPrompt, history: [ChatMessage(role: .user, content: "Hello")], tools: tools,
             sampling: SamplingSettings(maxTokens: 1), extra: extra)
    }

    //The engine refuses a JSON format together with tools, so the tools are left out
    static func body(systemPrompt: String?, history: [ChatMessage], tools: [ToolSpec], sampling: SamplingSettings, format: ReplyFormat? = nil,
                     toolResultLimit: Int? = nil, extra: [String: JSONValue] = [:], address: ((ChatPicture) -> String?)? = nil) -> Data
    {
        var body: [String: JSONValue] = [
            "messages": .array(messages(systemPrompt: systemPrompt, history: history, toolResultLimit: toolResultLimit, address: address)),
            "stream": .bool(true),
            "timings_per_token": .bool(true),
            "return_progress": .bool(true),
            "cache_prompt": .bool(true)
        ]
        for (key, name) in [(SamplingKey.temperature, "temperature"), (.topP, "top_p"), (.topK, "top_k"), (.minP, "min_p"), (.repeatPenalty, "repeat_penalty")]
        {
            if let value = key.within(sampling[key]) { body[name] = .number(value) }
        }
        if let maxTokens = sampling.maxTokens, maxTokens > 0 { body["max_tokens"] = .number(Double(maxTokens)) }
        if !tools.isEmpty, format == nil
        {
            //Same order every time, so the start of the prompt never changes
            let ordered = tools.sorted { $0.name < $1.name }
            body["tools"] = .array(ordered.map
            {
                .object(["type": .string("function"),
                         "function": .object(["name": .string($0.name), "description": .string($0.description),
                                              "parameters": $0.parameters])])
            })
        }
        for (key, value) in extra where body[key] == nil { body[key] = value }
        guard let format else { return JSONValue.object(body).data() }
        //Sent as text because JSONValue would change the order of the fields
        body["response_format"] = nil
        var data = JSONValue.object(body).data()
        data.removeLast()
        data.append(Data((",\"response_format\":" + format.requestText + "}").utf8))
        return data
    }
}

//Pulls <think> text apart from the answer, even when a tag is split between two chunks
struct ThinkSplitter
{
    private static let OPEN = "<think>"
    private static let CLOSE = "</think>"
    private var inside = false
    private var held = ""

    mutating func feed(_ chunk: String) -> (content: String, reasoning: String)
    {
        var content = ""
        var reasoning = ""
        var text = held + chunk
        held = ""
        while !text.isEmpty
        {
            let tag = inside ? ThinkSplitter.CLOSE : ThinkSplitter.OPEN
            if let range = text.range(of: tag)
            {
                let before = String(text[..<range.lowerBound])
                if inside { reasoning += before } else { content += before }
                inside.toggle()
                text = String(text[range.upperBound...])
                continue
            }
            var keep = 0
            for length in stride(from: min(tag.count - 1, text.count), to: 0, by: -1)
            {
                if tag.hasPrefix(String(text.suffix(length)))
                {
                    keep = length
                    break
                }
            }
            let ready = String(text.dropLast(keep))
            held = String(text.suffix(keep))
            if inside { reasoning += ready } else { content += ready }
            text = ""
        }
        return (content, reasoning)
    }

    mutating func finish() -> (content: String, reasoning: String)
    {
        let rest = held
        held = ""
        return inside ? ("", rest) : (rest, "")
    }
}

struct ChatStreamAccumulator
{
    static let MAX_TOOL_CALLS = 64 //More than this is a damaged stream

    var content = ""
    var reasoning = ""
    var toolCalls: [ToolCall] = []
    var finishReason: String?
    var timings: ServerTimings?
    var error: ChatError?
    private var splitter = ThinkSplitter()

    var errorMessage: String? { error?.errorDescription }

    struct Change: Equatable
    {
        var content = ""
        var reasoning = ""
        var toolCallsChanged = false
    }

    mutating func apply(_ json: JSONValue) -> Change
    {
        var change = Change()
        if let error = json["error"], !error.isNull
        {
            self.error = ChatError.decode(streamError: error)
            return change
        }
        if let latest = ServerTimings.decode(json["timings"]) { timings = latest }

        guard let choice = json["choices"]?[0] else { return change }
        if let reason = choice["finish_reason"]?.stringValue { finishReason = reason }
        //A reply that was not streamed has "message" instead of "delta"
        guard let delta = choice["delta"] ?? choice["message"] else { return change }

        if let text = delta["reasoning_content"]?.stringValue, !text.isEmpty
        {
            reasoning += text
            change.reasoning += text
        }
        if let text = delta["content"]?.stringValue, !text.isEmpty
        {
            let parts = splitter.feed(text)
            content += parts.content
            reasoning += parts.reasoning
            change.content += parts.content
            change.reasoning += parts.reasoning
        }

        for fragment in delta["tool_calls"]?.arrayValue ?? []
        {
            let function = fragment["function"]
            let id = fragment["id"]?.stringValue ?? ""
            let name = function?["name"]?.stringValue ?? ""
            var index: Int
            if let given = fragment["index"]
            {
                //The index comes from the engine, so check it before using it
                guard let whole = given.wholeNumber, whole >= 0, whole < ChatStreamAccumulator.MAX_TOOL_CALLS else { continue }
                index = whole
            }
            else
            {
                index = (!id.isEmpty || !name.isEmpty || toolCalls.isEmpty) ? toolCalls.count : toolCalls.count - 1
                if index >= ChatStreamAccumulator.MAX_TOOL_CALLS { continue }
            }
            while toolCalls.count <= index
            {
                toolCalls.append(ToolCall(id: "", name: "", arguments: ""))
            }
            if !id.isEmpty { toolCalls[index].id = id }
            toolCalls[index].name += name
            if let arguments = function?["arguments"]
            {
                if let text = arguments.stringValue { toolCalls[index].arguments += text }
                else if arguments.objectValue != nil { toolCalls[index].arguments += arguments.text() }
            }
            change.toolCallsChanged = true
        }
        return change
    }

    mutating func finish() -> Change
    {
        let parts = splitter.finish()
        content += parts.content
        reasoning += parts.reasoning
        toolCalls.removeAll { $0.name.isEmpty && $0.arguments.isEmpty }
        //Every call needs its own id so its result can be matched to it
        var seen: Set<String> = []
        for index in toolCalls.indices
        {
            if toolCalls[index].id.isEmpty || seen.contains(toolCalls[index].id)
            {
                toolCalls[index].id = "call_\(index)_\(UUID().uuidString.prefix(8))"
            }
            seen.insert(toolCalls[index].id)
        }
        return Change(content: parts.content, reasoning: parts.reasoning)
    }

    func stats(stoppedByUser: Bool, maxTokens: Int? = nil) -> MessageStats?
    {
        guard let timings else
        {
            return stoppedByUser ? MessageStats(stopReason: MessageStats.STOPPED) : nil
        }
        var stats = MessageStats()
        stats.tokensPerSecond = timings.predictedPerSecond
        stats.timeToFirstTokenMS = timings.promptMS
        stats.predictedTokens = timings.predictedTokens
        stats.promptTokens = timings.promptTokens
        stats.cachedTokens = timings.cachedTokens
        if timings.draftTokens > 0
        {
            stats.draftTokens = timings.draftTokens
            stats.draftAccepted = timings.draftAccepted
        }
        if stoppedByUser { stats.stopReason = MessageStats.STOPPED }
        else
        {
            switch finishReason
            {
            case "stop": stats.stopReason = "Finished"
            case "length":
                let askedFor = maxTokens.map { $0 > 0 && timings.predictedTokens >= $0 } ?? false
                stats.stopReason = askedFor ? MessageStats.TOKEN_LIMIT : MessageStats.CONTEXT_FULL
            case "tool_calls": stats.stopReason = "Tool call"
            default: stats.stopReason = finishReason ?? ""
            }
        }
        return stats
    }
}

extension MessageStats
{
    static let CONTEXT_FULL = "Context full"
    static let TOKEN_LIMIT = "Token limit reached"
    static let STOPPED = "Stopped"

    var stoppedForContext: Bool { stopReason == MessageStats.CONTEXT_FULL }

    var reasonToKnow: String?
    {
        switch stopReason
        {
        case "", "Finished", "Tool call": return nil
        case MessageStats.TOKEN_LIMIT: return "Stopped at the limit for one reply"
        case MessageStats.CONTEXT_FULL: return "Stopped because the context is full"
        default: return stopReason
        }
    }
}

enum ChatError: Error, LocalizedError, Equatable
{
    case server(String)
    case http(Int, String)
    case contextExceeded(promptTokens: Int, contextLength: Int)
    case notAStream(String) //A 200 reply that was not a chat reply
    case incomplete
    case connection(String)
    case tooManyToolRounds(Int)
    case badSchema(String)
    case engineFailed //Needs a fresh engine, see EngineRecovery

    var errorDescription: String?
    {
        switch self
        {
        case .server(let message): return message
        case .http(let code, let body): return "The engine answered with HTTP \(code). \(body)"
        case .contextExceeded(let prompt, let context):
            if prompt > 0 && context > 0
            {
                return "This chat no longer fits in the context: it needs \(prompt) tokens and the model was loaded with \(context)."
            }
            return "This chat no longer fits in the model's context."
        case .notAStream(let text): return "The engine sent a reply that could not be read. \(text)"
        case .incomplete: return "The engine closed the connection before the reply was finished."
        case .connection(let reason): return "The engine stopped answering. \(reason)"
        case .tooManyToolRounds(let rounds): return "The model asked for tools \(rounds) times in a row without answering, so the turn was stopped."
        case .badSchema(let reason): return "The engine could not use the schema for JSON only, so change it or take it away. It said: \(reason)"
        case .engineFailed: return EngineRecovery.CUT_SHORT
        }
    }

    var overflow: ContextOverflow?
    {
        if case .contextExceeded(let prompt, let context) = self { return ContextOverflow(promptTokens: prompt, contextLength: context) }
        return nil
    }

    static func decode(streamError error: JSONValue) -> ChatError
    {
        let message = error["message"]?.stringValue ?? error.stringValue ?? error.text()
        if isOverflow(type: error["type"]?.stringValue, message: message)
        {
            return .contextExceeded(promptTokens: max(error["n_prompt_tokens"]?.wholeNumber ?? 0, 0),
                                    contextLength: max(error["n_ctx"]?.wholeNumber ?? 0, 0))
        }
        if EngineRecovery.isComputeError(message) { return .engineFailed }
        if isAboutSchema(message) { return .badSchema(message.split(whereSeparator: \.isNewline).joined(separator: " ")) }
        return .server(message)
    }

    static func decode(status: Int, body: Data) -> ChatError
    {
        if let json = JSONValue.parse(body), let error = json["error"], !error.isNull
        {
            let decoded = decode(streamError: error)
            if case .server(let message) = decoded { return .http(status, message) }
            return decoded
        }
        let text = String(decoding: body.prefix(600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if isOverflow(type: nil, message: text) { return .contextExceeded(promptTokens: 0, contextLength: 0) }
        return .http(status, text)
    }

    private static func isAboutSchema(_ message: String) -> Bool
    {
        ["JSON schema", "failed to parse grammar", "empty grammar stack"].contains { message.contains($0) }
    }

    private static func isOverflow(type: String?, message: String) -> Bool
    {
        if type == "exceed_context_size_error" { return true }
        let lowered = message.lowercased()
        return lowered.contains("exceeds the available context size") || lowered.contains("context size exceeded")
    }
}

struct ToolOutcome: Equatable
{
    var text: String
    var isError = false
}

enum ToolDecision: Equatable
{
    case allow
    case deny
}

enum ChatEvent
{
    case started(ChatMessage)
    case delta(id: UUID, content: String, reasoning: String)
    case reading(ReadingProgress)
    case context(id: UUID, tokens: Int)
    case toolCalls(id: UUID, calls: [ToolCall])
    case finished(ChatMessage)
    case toolResult(ChatMessage)
    case engineFailed(ChatMessage)
}

struct ChatHooks
{
    var onEvent: (ChatEvent) -> Void
    var approve: (ToolCall) async -> ToolDecision
    var execute: (ToolCall) async -> ToolOutcome
}

enum ChatRunner
{
    static let MAX_TOOL_ROUNDS = 12 //Stops a model that keeps calling tools for ever
    static let STOPPED_BEFORE = "Stopped before this tool ran."
    static let STOPPED_DURING = "Stopped while this tool was running. It may still have finished."

    static func run(baseURL: URL, apiKey: String? = nil, modelName: String?, systemPrompt: String?,
                    history: [ChatMessage], tools: [ToolSpec], sampling: SamplingSettings, format: ReplyFormat? = nil,
                    toolResultLimit: Int? = nil, extra: [String: JSONValue] = [:], thinking: ThinkingLimit? = nil,
                    maxToolRounds: Int = MAX_TOOL_ROUNDS,
                    address: ((ChatPicture) -> String?)? = nil,
                    hooks: ChatHooks) async
    {
        var messages = history
        for _ in 0..<max(maxToolRounds, 1)
        {
            var extra = extra
            if let thinking
            {
                let used = ThinkingLimit.roughlyUsed(systemPrompt: systemPrompt, history: messages, tools: tools, trustCountsFrom: thinking.countStale ? history.count : 0)
                extra.merge(thinking.request(used: used)) { own, _ in own }
            }
            let reply = await streamOnce(baseURL: baseURL, apiKey: apiKey, modelName: modelName, systemPrompt: systemPrompt,
                                         history: messages, tools: tools, sampling: sampling, format: format,
                                         toolResultLimit: toolResultLimit, extra: extra, address: address, hooks: hooks)
            messages.append(reply)
            guard let calls = reply.toolCalls, !calls.isEmpty else { return }

            //Every call gets a result, even after Stop, so the chat can be sent again
            for call in calls
            {
                var result = ChatMessage(role: .tool)
                result.toolCallID = call.id
                result.toolName = call.name
                if Task.isCancelled
                {
                    result.content = STOPPED_BEFORE
                    result.error = "Stopped"
                }
                else if ToolArguments.parse(call.arguments) == nil
                {
                    //Never run a tool with anything other than what the user saw
                    result.content = ToolArguments.PROBLEM
                    result.error = "The arguments could not be read"
                }
                else
                {
                    let decision = await hooks.approve(call)
                    if Task.isCancelled
                    {
                        result.content = STOPPED_BEFORE
                        result.error = "Stopped"
                    }
                    else if decision == .allow
                    {
                        if let outcome = await untilStopped({ await hooks.execute(call) })
                        {
                            result.content = outcome.text
                            if outcome.isError { result.error = "The tool reported an error" }
                        }
                        else
                        {
                            result.content = STOPPED_DURING
                            result.error = "Stopped"
                        }
                    }
                    else
                    {
                        result.content = "The user did not allow this tool call."
                        result.denied = true
                    }
                }
                messages.append(result)
                hooks.onEvent(.toolResult(result))
            }
            if Task.isCancelled { return }
        }

        var note = ChatMessage(role: .assistant)
        note.modelName = modelName
        note.error = ChatError.tooManyToolRounds(max(maxToolRounds, 1)).errorDescription
        hooks.onEvent(.finished(note))
    }

    //Returns nil straight away when the turn is stopped, the work winds down on its own
    static func untilStopped<Value>(_ work: @escaping () async -> Value) async -> Value?
    {
        let results = AsyncStream<Value>
        { continuation in
            let task = Task
            {
                continuation.yield(await work())
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        for await value in results { return value }
        return nil
    }

    private static func streamOnce(baseURL: URL, apiKey: String?, modelName: String?, systemPrompt: String?,
                                   history: [ChatMessage], tools: [ToolSpec], sampling: SamplingSettings, format: ReplyFormat?,
                                   toolResultLimit: Int?, extra: [String: JSONValue], address: ((ChatPicture) -> String?)?,
                                   hooks: ChatHooks) async -> ChatMessage
    {
        var request = URLRequest(url: baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
        request.httpBody = ChatRequest.body(systemPrompt: systemPrompt, history: history, tools: tools, sampling: sampling, format: format,
                                            toolResultLimit: toolResultLimit, extra: extra, address: address)

        var message = ChatMessage(role: .assistant)
        message.modelName = modelName
        if format != nil { message.isJSON = true }
        hooks.onEvent(.started(message))

        var accumulator = ChatStreamAccumulator()
        var parser = SSEParser()
        var failure: ChatError?
        var sawEvent = false
        var done = false
        var raw = Data() //Kept in case the reply is not an event stream
        var lastContext = 0

        func take(_ event: SSEEvent) -> Bool
        {
            sawEvent = true
            if event.data == "[DONE]" { return true }
            guard var json = JSONValue.parse(event.data) else { return false }
            if event.event == "error", json["error"] == nil { json = .object(["error": json]) }
            let change = accumulator.apply(json)
            if let error = accumulator.error
            {
                failure = error
                return true
            }
            if let reading = ReadingProgress.decode(json["prompt_progress"]) { hooks.onEvent(.reading(reading)) }
            if !change.content.isEmpty || !change.reasoning.isEmpty
            {
                hooks.onEvent(.delta(id: message.id, content: change.content, reasoning: change.reasoning))
            }
            if change.toolCallsChanged { hooks.onEvent(.toolCalls(id: message.id, calls: accumulator.toolCalls)) }
            if let tokens = accumulator.timings?.contextTokens, tokens != lastContext
            {
                lastContext = tokens
                hooks.onEvent(.context(id: message.id, tokens: tokens))
            }
            return false
        }

        do
        {
            let (response, chunks) = try await HTTPStream.open(request)
            if response.statusCode != 200
            {
                var body = Data()
                for try await chunk in chunks where body.count < 1_000_000 { body.append(chunk) }
                throw ChatError.decode(status: response.statusCode, body: body)
            }
            reading: for try await chunk in chunks
            {
                if !sawEvent, raw.count < 262_144 { raw.append(chunk) }
                for event in parser.feed(chunk)
                {
                    if take(event)
                    {
                        done = true
                        break reading
                    }
                }
                if Task.isCancelled { break }
            }
            if !done, !Task.isCancelled, let last = parser.finish() { done = take(last) } //The last event may have no blank line after it
        }
        catch
        {
            //Stop cancels the task, which is not a failure
            let cancelled = Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError
            if !cancelled { failure = (error as? ChatError) ?? .connection(error.localizedDescription) }
        }
        let stopped = Task.isCancelled && failure == nil

        if failure == nil, !stopped
        {
            if !sawEvent
            {
                if let json = JSONValue.parse(raw), json["error"] != nil || json["choices"] != nil
                {
                    let change = accumulator.apply(json)
                    failure = accumulator.error
                    if !change.content.isEmpty || !change.reasoning.isEmpty
                    {
                        hooks.onEvent(.delta(id: message.id, content: change.content, reasoning: change.reasoning))
                    }
                }
                else
                {
                    failure = raw.isEmpty ? .incomplete : .notAStream(String(decoding: raw.prefix(300), as: UTF8.self))
                }
            }
            else if !done, accumulator.finishReason == nil
            {
                failure = .incomplete
            }
        }

        let tail = accumulator.finish()
        if !tail.content.isEmpty || !tail.reasoning.isEmpty
        {
            hooks.onEvent(.delta(id: message.id, content: tail.content, reasoning: tail.reasoning))
        }
        message.content = accumulator.content
        message.reasoning = accumulator.reasoning.isEmpty ? nil : accumulator.reasoning
        //A call cut off part way has half-written arguments, so drop it
        message.toolCalls = (stopped || failure != nil || accumulator.toolCalls.isEmpty) ? nil : accumulator.toolCalls
        message.stats = accumulator.stats(stoppedByUser: stopped, maxTokens: sampling.maxTokens)
        if format != nil, !message.content.isEmpty { message.isJSON = ReplyFormat.isJSON(message.content) }
        message.error = failure?.errorDescription
        message.overflow = failure?.overflow
        hooks.onEvent(.finished(message))
        if failure == .engineFailed { hooks.onEvent(.engineFailed(message)) }
        return message
    }
}

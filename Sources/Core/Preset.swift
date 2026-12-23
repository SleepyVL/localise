import Foundation

//Picking a preset copies its values into the chat, so changing or deleting it later is safe

struct PresetValues: Codable, Equatable
{
    var systemPrompt: String?
    var sampling: SamplingSettings? //Never holds maxTokens
    var replyFormat: ReplyFormat?
    var thinkingOff: Bool?
    var thinkingLevel: String? //Kept but not sent when the loaded model does not know it
    var thinkingLimit: Int?

    init()
    {
    }

    var tidy: PresetValues
    {
        var result = self
        if systemPrompt?.isEmpty == true { result.systemPrompt = nil }
        result.sampling?.maxTokens = nil
        if result.sampling == SamplingSettings() { result.sampling = nil }
        if thinkingOff != true { result.thinkingOff = nil }
        return result
    }

    func matches(_ other: PresetValues, usualLevel: String? = nil) -> Bool
    {
        func plain(_ values: PresetValues) -> PresetValues
        {
            var result = values.tidy
            if result.thinkingLevel == usualLevel { result.thinkingLevel = nil }
            return result
        }
        return plain(self) == plain(other)
    }

    //One value that cannot be read must not lose the whole chat, so it is left out
    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        systemPrompt = (try? container.decodeIfPresent(String.self, forKey: .systemPrompt)) ?? nil
        sampling = (try? container.decodeIfPresent(SamplingSettings.self, forKey: .sampling)) ?? nil
        replyFormat = (try? container.decodeIfPresent(ReplyFormat.self, forKey: .replyFormat)) ?? nil
        thinkingOff = (try? container.decodeIfPresent(Bool.self, forKey: .thinkingOff)) ?? nil
        thinkingLevel = (try? container.decodeIfPresent(String.self, forKey: .thinkingLevel)) ?? nil
        thinkingLimit = (try? container.decodeIfPresent(Int.self, forKey: .thinkingLimit)) ?? nil
    }
}

struct Preset: Equatable, Identifiable
{
    var id: UUID
    var name: String
    var values: PresetValues
    var notes: [String] = [] //What was left out of its file
    var file: URL?
    var source: [String: JSONValue] = [:] //The file as it was read, so keys this version does not know are kept
}

struct ChatPreset: Codable, Equatable
{
    var id: UUID
    var name: String
    var values: PresetValues //To tell a change made here from a change to the preset
    var before: PresetValues //The chat's own values, which picking None puts back
    var staleBefore: Bool?
    var lastMessage: UUID? //The latest message when it was picked

    init(id: UUID, name: String, values: PresetValues, before: PresetValues, staleBefore: Bool? = nil, lastMessage: UUID? = nil)
    {
        (self.id, self.name, self.values, self.before, self.staleBefore, self.lastMessage) = (id, name, values, before, staleBefore, lastMessage)
    }

    init(from decoder: Decoder) throws
    {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        id = (try? container?.decode(UUID.self, forKey: .id)) ?? UUID() //A new id, so the chat keeps its values
        name = (try? container?.decode(String.self, forKey: .name)) ?? "Preset"
        values = (try? container?.decode(PresetValues.self, forKey: .values)) ?? PresetValues()
        before = (try? container?.decode(PresetValues.self, forKey: .before)) ?? PresetValues()
        staleBefore = try? container?.decodeIfPresent(Bool.self, forKey: .staleBefore)
        lastMessage = try? container?.decodeIfPresent(UUID.self, forKey: .lastMessage)
    }
}

extension Conversation
{
    var presetValues: PresetValues
    {
        get
        {
            var values = PresetValues()
            values.systemPrompt = systemPrompt
            values.sampling = sampling
            values.replyFormat = replyFormat
            values.thinkingOff = thinkingOff
            values.thinkingLevel = thinkingLevel
            values.thinkingLimit = thinkingLimit
            return values.tidy
        }
        set
        {
            let maxTokens = sampling?.maxTokens
            systemPrompt = newValue.systemPrompt
            sampling = newValue.sampling
            if let maxTokens
            {
                sampling = sampling ?? SamplingSettings()
                sampling?.maxTokens = maxTokens
            }
            replyFormat = newValue.replyFormat
            thinkingOff = newValue.thinkingOff
            thinkingLevel = newValue.thinkingLevel
            thinkingLimit = newValue.thinkingLimit
        }
    }

    mutating func pick(_ picked: Preset?, usualPrompt: String)
    {
        if picked == nil, preset == nil { return }
        let promptWas = systemPrompt ?? usualPrompt
        let own = preset ?? unpicked
        presetValues = picked?.values ?? own.before
        preset = picked.map { ChatPreset(id: $0.id, name: $0.name, values: $0.values, before: own.before, staleBefore: own.staleBefore, lastMessage: own.lastMessage) }
        //The engine's count holds again if nothing was sent since
        let prompt = systemPrompt ?? usualPrompt
        if messages.last?.id == own.lastMessage, prompt == own.before.systemPrompt ?? usualPrompt { countStale = own.staleBefore }
        else if prompt != promptWas, !messages.isEmpty { countStale = true }
    }

    mutating func hold(_ saved: Preset)
    {
        let own = preset ?? unpicked
        presetValues = saved.values
        preset = ChatPreset(id: saved.id, name: saved.name, values: saved.values, before: own.before, staleBefore: own.staleBefore, lastMessage: own.lastMessage)
    }

    private var unpicked: ChatPreset
    {
        var before = presetValues
        (before.systemPrompt, before.thinkingOff) = (systemPrompt, thinkingOff)
        return ChatPreset(id: UUID(), name: "", values: PresetValues(), before: before, staleBefore: countStale, lastMessage: messages.last?.id)
    }
}

struct PresetStanding: Equatable
{
    var name: String
    var onThisMac: Bool
    var changed: Bool
    var edited: Bool
    var newer: Bool

    static func of(_ chat: Conversation?, presets: [Preset], usualLevel: String? = nil) -> PresetStanding?
    {
        guard let chat, let link = chat.preset else { return nil }
        let preset = presets.first { $0.id == link.id }
        let now = chat.presetValues
        let edited = !now.matches(link.values, usualLevel: usualLevel)
        let changed = preset.map { !now.matches($0.values, usualLevel: usualLevel) } ?? edited
        return PresetStanding(name: preset?.name ?? link.name, onThisMac: preset != nil, changed: changed, edited: edited && changed,
                              newer: changed && preset.map { !$0.values.matches(link.values, usualLevel: usualLevel) } ?? false)
    }
}

//The presets are JSON files that can be written by hand, and any value can be missing
enum PresetFile
{
    static let KIND = "localise-preset"
    static let VERSION = 1
    static let MOST_BYTES = 4_000_000
    static let RANGES: (temperature: ClosedRange<Double>, topP: ClosedRange<Double>, topK: ClosedRange<Double>, minP: ClosedRange<Double>,
                        repeatPenalty: ClosedRange<Double>, limit: ClosedRange<Double>)
        = (0...2, 0...1, 0...1000, 0...1, 0.5...2, 0...1_000_000)
    private static let SETTINGS = ["systemPrompt", "sampling", "replyFormat", "thinking"]
    private static let SAMPLING = ["temperature", "topP", "topK", "minP", "repeatPenalty"]
    private static let THINKING = ["off", "level", "limit"]

    struct Refusal: LocalizedError, Equatable
    {
        var reason: String
        var errorDescription: String? { reason }
    }

    //fallbackName is for a file with no name in it, usually the file's own name
    static func read(_ data: Data, fallbackName: String) throws -> Preset
    {
        if data.count > MOST_BYTES { throw Refusal(reason: "is far too big to be a preset") }
        guard let json = JSONValue.parse(data) else { throw Refusal(reason: "is damaged: it is not complete JSON") }
        guard let file = json.objectValue else { throw Refusal(reason: "is not a preset") }
        let marked = file["kind"]?.stringValue == KIND
        if !marked, file["kind"] != nil || !SETTINGS.contains(where: { file[$0] != nil }) { throw Refusal(reason: "is not a preset") }
        if let version = file["version"], !version.isNull
        {
            guard let number = version.doubleValue else { throw Refusal(reason: "is damaged: its version is not a number") }
            if number > Double(VERSION) { throw Refusal(reason: "was made by a newer version of \(AppInfo.name)") }
        }

        var notes: [String] = []
        var strangers = file.keys.filter { !(["kind", "version", "id", "name"] + SETTINGS).contains($0) }
        func part(_ key: String, _ title: String, knows: [String]) -> [String: JSONValue]?
        {
            guard let value = file[key], !value.isNull else { return nil }
            guard let object = value.objectValue else
            {
                notes.append("\(title) could not be read from its file, so it is left unset.")
                return nil
            }
            strangers += object.keys.filter { !knows.contains($0) }
            return object
        }
        func number(_ value: JSONValue?, _ title: String, _ range: ClosedRange<Double>, whole: Bool = false) -> Double?
        {
            guard let value, !value.isNull else { return nil }
            guard let number = value.doubleValue, number.isFinite, !whole || number == number.rounded() else
            {
                notes.append("\(title) is not \(whole ? "a whole number" : "a number") in its file, so it is left unset.")
                return nil
            }
            if range.contains(number) { return number }
            notes.append("\(title) is \(PresetWords.number(number)) in its file, which is outside \(PresetWords.number(range.lowerBound)) to \(PresetWords.number(range.upperBound)), so it is left unset.")
            return nil
        }
        func words(_ value: JSONValue?, _ title: String) -> String?
        {
            guard let value, !value.isNull else { return nil }
            if let text = value.stringValue { return text.isEmpty ? nil : text }
            notes.append("\(title) is not text in its file, so it is left unset.")
            return nil
        }

        var values = PresetValues()
        values.systemPrompt = words(file["systemPrompt"], "The instructions")
        if let chosen = part("sampling", "Sampling", knows: SAMPLING)
        {
            var sampling = SamplingSettings()
            sampling.temperature = number(chosen["temperature"], "Temperature", RANGES.temperature)
            sampling.topP = number(chosen["topP"], "Top-p", RANGES.topP)
            sampling.topK = number(chosen["topK"], "Top-k", RANGES.topK, whole: true).map { Int($0) }
            sampling.minP = number(chosen["minP"], "Min-p", RANGES.minP)
            sampling.repeatPenalty = number(chosen["repeatPenalty"], "Repeat penalty", RANGES.repeatPenalty)
            values.sampling = sampling
        }
        if let format = part("replyFormat", "The reply format", knows: ["schema"])
        {
            switch format["schema"] ?? .null
            {
            case .null: values.replyFormat = ReplyFormat(schema: nil)
            case .string(let schema): values.replyFormat = ReplyFormat(schema: schema.isEmpty ? nil : schema)
            case .object(let schema): values.replyFormat = ReplyFormat(schema: JSONValue.object(schema).text(pretty: true)) //Easier to write by hand than JSON inside text
            default: notes.append("The JSON schema could not be read from its file, so the reply format is left unset.")
            }
        }
        if let thinking = part("thinking", "Thinking", knows: THINKING)
        {
            if let off = thinking["off"], !off.isNull
            {
                if let off = off.boolValue { values.thinkingOff = off ? true : nil }
                else { notes.append("Thinking \"off\" is not true or false in its file, so it is left unset.") }
            }
            values.thinkingLevel = words(thinking["level"], "The thinking level")
            values.thinkingLimit = number(thinking["limit"], "The thinking limit", RANGES.limit, whole: true).map { Int($0) }
        }

        if !strangers.isEmpty
        {
            let named = strangers.sorted().prefix(3).map { "\"\(PresetWords.short($0, 30))\"" }.joined(separator: ", ")
            let more = strangers.count > 3 ? " and \(strangers.count - 3) more" : ""
            notes.append("Its file also holds \(named)\(more), which this version does not use.")
        }

        var name = PresetWords.clean(file["name"]?.stringValue ?? "")
        if name.isEmpty
        {
            name = PresetWords.clean(fallbackName)
            if name.isEmpty { name = "Preset" }
            notes.append("Its file does not say what it is called, so it goes by the file's name.")
        }
        return Preset(id: id(in: file) ?? UUID(), name: name, values: values.tidy, notes: notes, source: file)
    }

    static func id(in file: [String: JSONValue]) -> UUID?
    {
        file["id"]?.stringValue.flatMap { UUID(uuidString: $0) }
    }

    //Keys this version does not know stay as they were
    static func object(for preset: Preset) -> [String: JSONValue]
    {
        func part(_ key: String, _ own: [String: JSONValue], knows: [String]) -> JSONValue?
        {
            let kept = (preset.source[key]?.objectValue ?? [:]).filter { !knows.contains($0.key) }
            let all = kept.merging(own) { _, new in new }
            return all.isEmpty ? nil : .object(all)
        }
        let values = preset.values.tidy
        var file = renamed(preset)
        file["systemPrompt"] = values.systemPrompt.map { .string($0) }
        var sampling: [String: JSONValue] = [:]
        sampling["temperature"] = values.sampling?.temperature.map { .number($0) }
        sampling["topP"] = values.sampling?.topP.map { .number($0) }
        sampling["topK"] = values.sampling?.topK.map { .number(Double($0)) }
        sampling["minP"] = values.sampling?.minP.map { .number($0) }
        sampling["repeatPenalty"] = values.sampling?.repeatPenalty.map { .number($0) }
        file["sampling"] = part("sampling", sampling, knows: SAMPLING)
        //The format is on when this is there, so all of it goes when it is not set
        if let format = values.replyFormat
        {
            file["replyFormat"] = part("replyFormat", format.schema.map { ["schema": .string($0)] } ?? [:], knows: ["schema"]) ?? .object([:])
        }
        else { file["replyFormat"] = nil }
        var thinking: [String: JSONValue] = [:]
        if values.thinkingOff == true { thinking["off"] = .bool(true) }
        thinking["level"] = values.thinkingLevel.map { .string($0) }
        thinking["limit"] = values.thinkingLimit.map { .number(Double($0)) }
        file["thinking"] = part("thinking", thinking, knows: THINKING)
        return file
    }

    static func renamed(_ preset: Preset) -> [String: JSONValue]
    {
        var file = preset.source
        file["kind"] = .string(KIND)
        file["version"] = .number(Double(VERSION))
        file["id"] = .string(preset.id.uuidString)
        file["name"] = .string(preset.name)
        return file
    }
}

enum PresetWords
{
    static let LONGEST_NAME = 60
    static let UNSET = "Not set means the preset says nothing about it. The chat then uses what you chose for the model in the settings panel, or else in Settings. With neither, nothing is sent and the model decides."

    static func clean(_ name: String) -> String
    {
        //CharacterSet.controlCharacters would break some emoji and scripts
        String(String.UnicodeScalarView(name.unicodeScalars.map { $0.properties.generalCategory == .control ? " " : $0 }))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func short(_ text: String, _ most: Int = LONGEST_NAME) -> String
    {
        text.count > most ? text.prefix(most).trimmingCharacters(in: .whitespaces) + "..." : text
    }

    static func number(_ value: Double) -> String
    {
        value == value.rounded() && abs(value) < 1e9 ? String(Int(value)) : "\(value)"
    }

    struct Line: Equatable
    {
        var label: String
        var value: String?
    }

    static func lines(_ values: PresetValues) -> [Line]
    {
        let count = values.systemPrompt?.split(whereSeparator: \.isWhitespace).count
        return [Line(label: "Instructions", value: count.map { $0 == 0 ? "None at all" : "\($0) word\($0 == 1 ? "" : "s")" }),
                Line(label: "Temperature", value: values.sampling?.temperature.map(number)),
                Line(label: "Top-p", value: values.sampling?.topP.map(number)),
                Line(label: "Top-k", value: values.sampling?.topK.map { "\($0)" }),
                Line(label: "Min-p", value: values.sampling?.minP.map(number)),
                Line(label: "Repeat penalty", value: values.sampling?.repeatPenalty.map(number)),
                Line(label: "Reply format", value: values.replyFormat.map { $0.schema == nil ? "JSON" : "JSON with a schema" }),
                Line(label: "Thinking", value: values.thinkingOff == true ? "Off" : values.thinkingLevel.map { short(ThinkingLevels.name($0), 24) }),
                Line(label: "Thinking limit", value: values.thinkingLimit.map { ThinkingLimit.name($0) })]
    }

    static func summary(_ values: PresetValues) -> String
    {
        let parts = lines(values).compactMap
        { line -> String? in
            guard let value = line.value else { return nil }
            switch line.label
            {
            case "Instructions": return "the instructions"
            case "Reply format": return value
            case "Thinking", "Thinking limit": return line.label.lowercased() + " " + value.lowercased()
            default: return line.label.lowercased() + " " + value
            }
        }
        if parts.isEmpty { return "Sets nothing. Everything uses the model's settings in this panel." }
        let all = parts.joined(separator: ", ")
        return "Sets \(all)." + (parts.count < lines(values).count ? " The rest uses the model's settings in this panel." : "")
    }

    //Kept for a model that can use them
    static func unheeded(_ values: PresetValues, model: String, thinks: Bool, levels: ThinkingLevels?, canSwitch: Bool, canLimit: Bool) -> String?
    {
        if values.thinkingOff == true { return !thinks || canSwitch ? nil : "\(model) cannot be asked not to think, so it still does." }
        guard values.thinkingLevel != nil || values.thinkingLimit != nil else { return nil }
        if !thinks { return "\(model) does not think before it answers, so the thinking settings do nothing here." }
        if let level = values.thinkingLevel, levels?.words.contains(level) != true
        {
            return "\(model) does not have the thinking level \(short(ThinkingLevels.name(level), 24)), so it thinks as it usually does."
        }
        return values.thinkingLimit == nil || canLimit ? nil : "This engine cannot limit how long \(model) thinks."
    }

    static func deleting(chats: Int) -> String
    {
        let file = "The preset's file is removed from disk. It cannot be undone."
        if chats == 0 { return "No chat uses it. " + file }
        if chats == 1 { return "1 chat uses it. It keeps the settings it was given, so what it sends does not change. " + file }
        return "\(chats) chats use it. They keep the settings they were given, so what they send does not change. " + file
    }

    static func reading(tokens: Int, prompt: Bool, tools: Bool = false) -> String
    {
        let other = prompt ? "other instructions" : tools ? "other tools" : "another thinking level"
        let about = (Int((Double(tokens) / 100).rounded()) * 100).formatted(.number.locale(Locale(identifier: "en_GB")))
        return "The next reply starts by reading this chat again, about \(about) tokens, because the engine read it with \(other)."
    }
}

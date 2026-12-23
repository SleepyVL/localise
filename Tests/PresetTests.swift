import Foundation

func runPresetTests()
{
    let words = SamplingSettings(temperature: 0.2, topK: 20)

    func full() -> PresetValues
    {
        var values = PresetValues()
        values.systemPrompt = "Check every claim."
        values.sampling = words
        values.replyFormat = ReplyFormat(schema: "{\"type\":\"object\"}")
        values.thinkingLevel = "high"
        values.thinkingLimit = 3000
        return values
    }

    func bytes(_ chat: Conversation, model: ModelSettings = ModelSettings(), app: AppSettings = AppSettings()) -> String
    {
        let levels = ThinkingLevels(template: "{% if reasoning_effort not in ('low', 'high') %}{% endif %}{% set e = reasoning_effort if x else 'low' %}")
        var extra = chat.thinkingOff == true ? ["chat_template_kwargs": JSONValue.object(["enable_thinking": .bool(false)])] : levels?.request(chat.thinkingLevel) ?? [:]
        let limit = ThinkingLimit(choice: chat.thinkingLimit, contextLength: 16384, limitKey: "cap", countStale: chat.countStale == true)
        let used = ThinkingLimit.roughlyUsed(systemPrompt: chat.systemPrompt ?? app.systemPrompt, history: chat.sentMessages, tools: [], trustCountsFrom: limit.countStale ? chat.messages.count : 0)
        if chat.thinkingOff != true { extra.merge(limit.request(used: used)) { own, _ in own } }
        return String(decoding: ChatRequest.body(systemPrompt: AppSettings.composeSystemPrompt(userPrompt: chat.systemPrompt ?? app.systemPrompt, skills: []), history: chat.sentMessages, tools: [],
                                                 sampling: SamplingSettings.chosen(chat: chat.sampling, model: model, app: app), extra: extra), as: UTF8.self)
    }

    func talk() -> Conversation
    {
        var chat = Conversation()
        var reply = ChatMessage(role: .assistant, content: "Hello")
        reply.stats = MessageStats(predictedTokens: 10, promptTokens: 5000, cachedTokens: 0)
        chat.messages = [ChatMessage(role: .user, content: "Hi"), reply]
        return chat
    }

    test("Presets: an untouched chat sends what it always did, and None after any preset sends those very bytes again")
    {
        var chat = talk()
        let before = bytes(chat)
        let untouched = chat
        expect(!before.contains("temperature") && !before.contains("system") && !before.contains("top_"))
        chat.pick(Preset(id: UUID(), name: "Full", values: full()), usualPrompt: "")
        let given = bytes(chat)
        for part in ["\"temperature\":0.2", "\"top_k\":20", "Check every claim.", "\"reasoning_effort\":\"high\"", "\"cap\":3000"] { expect(given.contains(part), part) }
        expect(!given.contains("top_p") && !given.contains("min_p") && !given.contains("repeat_penalty"), "what it does not set is not sent")
        expectEqual(chat.countStale, true, "the engine's count was for another prompt")
        var other = PresetValues()
        other.thinkingOff = true
        chat.pick(Preset(id: UUID(), name: "Second", values: other), usualPrompt: "")
        chat.pick(nil, usualPrompt: "")
        expectEqual(bytes(chat), before)
        expectEqual(chat, untouched, "nothing of it is left in the chat")

        //One of these choices is not part of a preset
        chat.systemPrompt = "  Mine "
        chat.sampling = SamplingSettings(topP: 0.5, maxTokens: 50)
        chat.thinkingLimit = 1000
        let own = chat
        chat.pick(Preset(id: UUID(), name: "Full", values: full()), usualPrompt: "")
        expectEqual(chat.sampling, SamplingSettings(temperature: 0.2, topK: 20, maxTokens: 50))
        chat.systemPrompt = "Changed here"
        chat.pick(nil, usualPrompt: "")
        expectEqual(chat, own)
        chat.pick(nil, usualPrompt: "")
        expectEqual(chat, own, "None without a preset does nothing")
    }

    test("Presets: the engine's count is trusted again only where it still holds")
    {
        let preset = Preset(id: UUID(), name: "Full", values: full())
        var chat = talk()
        chat.pick(preset, usualPrompt: "")
        chat.messages.append(ChatMessage(role: .user, content: "More"))
        chat.countStale = nil //The engine counted with the preset
        chat.pick(nil, usualPrompt: "")
        expectEqual(chat.countStale, true)
        chat = talk()
        chat.pick(Preset(id: UUID(), name: "Cool", values: { var v = PresetValues(); v.sampling = words; return v }()), usualPrompt: "")
        expect(chat.countStale == nil, "the same prompt is not read again")
        chat = Conversation()
        chat.pick(preset, usualPrompt: "")
        expect(chat.countStale == nil, "nothing to count in an empty chat")
    }

    test("Presets: what a preset does not set still follows the model's own setting")
    {
        var chat = Conversation()
        chat.pick(Preset(id: UUID(), name: "Cool", values: { var v = PresetValues(); v.sampling = words; return v }()), usualPrompt: "")
        let sent = bytes(chat, model: ModelSettings(temperature: 1, topP: 0.8), app: { var app = AppSettings(); app.systemPrompt = "Usual"; return app }())
        expect(sent.contains("\"temperature\":0.2") && sent.contains("\"top_p\":0.8") && sent.contains("Usual"))
    }

    test("Presets: saving a chat as one changes nothing that is sent")
    {
        var chat = talk()
        chat.systemPrompt = "Mine"
        chat.sampling = SamplingSettings(minP: 0.1)
        let (was, own) = (bytes(chat), chat)
        chat.hold(Preset(id: UUID(), name: "Mine", values: chat.presetValues))
        expectEqual(bytes(chat), was)
        expect(PresetStanding.of(chat, presets: [])?.changed == false)
        chat.pick(nil, usualPrompt: "")
        expectEqual(chat, own)
    }

    test("Presets: how a chat stands to its preset")
    {
        var preset = Preset(id: UUID(), name: "Full", values: full())
        var chat = Conversation()
        expect(PresetStanding.of(chat, presets: [preset]) == nil)
        chat.pick(preset, usualPrompt: "")
        expectEqual(PresetStanding.of(chat, presets: [preset]), PresetStanding(name: "Full", onThisMac: true, changed: false, edited: false, newer: false))
        chat.thinkingLevel = nil
        expectEqual(PresetStanding.of(chat, presets: [preset])?.edited, true)
        expectEqual(PresetStanding.of(chat, presets: [preset], usualLevel: "high")?.changed, false, "the usual level by name is the same as none")
        chat.thinkingLevel = "high"
        preset.name = "Renamed"
        preset.values.systemPrompt = "Newer"
        expectEqual(PresetStanding.of(chat, presets: [preset]), PresetStanding(name: "Renamed", onThisMac: true, changed: true, edited: false, newer: true))
        expectEqual(PresetStanding.of(chat, presets: []), PresetStanding(name: "Full", onThisMac: false, changed: false, edited: false, newer: false), "not on this Mac")
        chat.systemPrompt = "Newer"
        expectEqual(PresetStanding.of(chat, presets: [preset])?.changed, false, "made the same by hand")
    }

    test("Presets: a chat keeps its preset when saved, and a damaged note of it costs neither the chat nor its settings")
    {
        let store = ConversationStore(folder: temporaryFolder("conversations"))
        var chat = talk()
        (chat.created, chat.updated) = (Date(timeIntervalSince1970: 1000), Date(timeIntervalSince1970: 1000))
        for index in chat.messages.indices { chat.messages[index].date = Date(timeIntervalSince1970: 1000) }
        let plain = chat
        chat.pick(Preset(id: UUID(), name: "Full", values: full()), usualPrompt: "")
        store.save(chat)
        expectEqual(store.loadAll(), [chat])
        let file = store.folder.appendingPathComponent("\(chat.id.uuidString).json")
        for (key, value) in [("preset", JSONValue.string("junk")), ("preset", .object(["id": .number(4), "values": .array([]), "before": .object(["sampling": .string("x")])]))]
        {
            var json = JSONValue.parse(try Data(contentsOf: file))!.objectValue!
            json[key] = value
            try JSONValue.object(json).data().write(to: file)
            expectEqual(store.loadAll().first?.systemPrompt, "Check every claim.", "\(value.text())")
            expectEqual(store.loadAll().first?.sampling, words)
        }
        store.save(plain)
        let saved = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        expect(!saved.contains("preset"), "an untouched chat's file says nothing of presets")
    }

    runPresetFileTests(full: full())
}

private func runPresetFileTests(full: PresetValues)
{
    func write(_ text: String, _ name: String, _ store: PresetStore) throws
    {
        try FileManager.default.createDirectory(at: store.folder, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: store.folder.appendingPathComponent(name))
    }

    func text(_ name: String, _ store: PresetStore) -> String
    {
        (try? String(contentsOf: store.folder.appendingPathComponent(name), encoding: .utf8)) ?? ""
    }

    func fails(_ work: () throws -> Void) -> String
    {
        do { try work(); return "" } catch { return error.localizedDescription }
    }

    func files(_ store: PresetStore) -> [String]
    {
        ((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? []).sorted()
    }

    test("Preset files: save, read back, update, rename and delete, one file each")
    {
        let store = PresetStore(folder: temporaryFolder("presets").appendingPathComponent("not/yet"))
        expectEqual(store.list(), PresetStore.Listing(), "no folder yet")
        var preset = try store.create(name: "  Careful \n reviewer ", values: full)
        expectEqual(preset.name, "Careful reviewer")
        expectEqual(files(store), ["Careful reviewer.json"])
        expectEqual(store.list().presets, [preset])
        let empty = try store.create(name: "Plain", values: PresetValues())
        expectEqual(store.list().presets.map(\.name), ["Careful reviewer", "Plain"])
        expectEqual(store.list().presets.last?.values, PresetValues())

        preset = try store.update(preset, values: { var v = PresetValues(); v.thinkingOff = true; v.replyFormat = ReplyFormat(schema: nil); return v }())
        expectEqual(store.list().presets.first, preset)
        expect(text("Careful reviewer.json", store).contains("\"replyFormat\""))
        preset = try store.rename(preset, to: "Strict / fast")
        expectEqual(files(store), ["Plain.json", "Strict - fast.json"])
        expectEqual(store.list().presets.last, preset)
        preset = try store.rename(preset, to: "STRICT / fast")
        expectEqual(files(store), ["Plain.json", "STRICT - fast.json"], "only the capitals changed")
        try store.delete(preset)
        try store.delete(preset)
        expectEqual(store.list().presets, [empty])
    }

    test("Preset files: names that are empty, taken, far too long or not fit for a file")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        let first = try store.create(name: "Careful", values: full)
        expectEqual(fails { try store.create(name: " \n ", values: full) }, "Give it a name.")
        expectEqual(fails { try store.create(name: "careful ", values: full) }, "There is already a preset called careful.")
        expectEqual(fails { try store.create(name: String(repeating: "x", count: 61), values: full) }, "That is 61 characters. 60 is the most.")
        let second = try store.create(name: "../../etc: passwd", values: full)
        expectEqual(fails { try store.rename(second, to: "CAREFUL") }, "There is already a preset called CAREFUL.")
        expectEqual(files(store).count, 2)
        expect(second.file?.deletingLastPathComponent().path == store.folder.path, "it stays in the folder: \(second.file?.path ?? "")")
        expectEqual(try store.rename(first, to: "careful").name, "careful", "its own name in other capitals")
        for name in ["...", "\u{1F600}\u{1F600}", String(repeating: "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 60)]
        {
            try store.create(name: name, values: PresetValues())
            expect(store.list().presets.contains { $0.name == name }, name)
        }
        expectEqual(store.list().problems, [])
    }

    test("Preset files: one that cannot be read is named, left alone and never written over")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        let good = try store.create(name: "Good", values: full)
        let bad = ["Broken.json": ("{ \"kind\": \"localise-pres", "damaged"), "Newer.json": ("{\"kind\":\"localise-preset\",\"version\":2,\"name\":\"N\"}", "newer version"),
                   "List.json": ("[1]", "not a preset"), "Other.json": ("{\"name\":\"x\",\"operation\":{\"fields\":[]}}", "not a preset"), "Empty.json": ("", "damaged"),
                   "Version.json": ("{\"kind\":\"localise-preset\",\"version\":\"two\"}", "version is not a number")]
        for (name, content) in bad { try write(content.0, name, store) }
        try FileManager.default.createDirectory(at: store.folder.appendingPathComponent("Folder.json"), withIntermediateDirectories: true)
        try write("x", ".hidden.json", store)
        try write("x", "notes.txt", store)
        let listing = store.list()
        expectEqual(listing.presets, [good])
        expectEqual(listing.problems.count, 7)
        for (name, content) in bad { expect(listing.problems.contains { $0.hasPrefix(name) && $0.contains(content.1) && $0.hasSuffix("It was left as it is.") }, "\(name): \(listing.problems)") }

        for name in bad.keys { try store.create(name: String(name.dropLast(5)), values: full) }
        _ = try store.rename(good, to: "Folder")
        for (name, content) in bad { expectEqual(text(name, store), content.0, name) }
        expect(files(store).contains("Broken 2.json") && files(store).contains("Folder 2.json"))
    }

    test("Preset files: a file that changed underneath is not written over either")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        let preset = try store.create(name: "Good", values: full)
        try write("{ half", "Good.json", store)
        expect(fails { try store.update(preset, values: PresetValues()) }.contains("damaged"))
        expect(fails { try store.rename(preset, to: "Other") }.contains("left as it is"))
        expectEqual(text("Good.json", store), "{ half")
        try write("{\"kind\":\"localise-preset\",\"version\":1,\"name\":\"Good\",\"systemPrompt\":\"By hand\"}", "Good.json", store)
        expect(fails { try store.update(preset, values: PresetValues()) }.contains("changed outside"))
        expect(text("Good.json", store).contains("By hand"))
        try FileManager.default.removeItem(at: store.folder.appendingPathComponent("Good.json"))
        try store.update(preset, values: full)
        expectEqual(store.list().presets.first?.id, preset.id, "taken away meanwhile, so it is written afresh")
        let other = try store.create(name: "Kept", values: full)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: store.folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.folder.path) }
        expect(!fails { try store.update(other, values: PresetValues()) }.isEmpty, "a folder that cannot be written to")
        expect(!fails { try store.create(name: "New", values: full) }.isEmpty)
        expectEqual(store.list().presets.last?.values, full)
    }

    test("Preset files: values that make no sense are left unset and said, and the rest is kept")
    {
        let text = """
        {"systemPrompt": "Keep me", "colour": "red", "sampling": {"temperature": 9, "topP": -0.1, "topK": 2.5, "minP": "low", "repeatPenalty": 1.1, "maxTokens": 5},
         "replyFormat": {"schema": {"type": "object"}}, "thinking": {"off": "yes", "level": 3, "limit": -1}}
        """
        let preset = try PresetFile.read(Data(text.utf8), fallbackName: "By hand")
        expectEqual(preset.name, "By hand")
        expectEqual(preset.values.systemPrompt, "Keep me")
        expectEqual(preset.values.sampling, SamplingSettings(repeatPenalty: 1.1))
        expectEqual(JSONValue.parse(preset.values.replyFormat?.schema ?? ""), .object(["type": .string("object")]))
        expect(preset.values.thinkingOff == nil && preset.values.thinkingLevel == nil && preset.values.thinkingLimit == nil)
        let said = preset.notes.joined(separator: "\n")
        for part in ["Temperature is 9 in its file, which is outside 0 to 2, so it is left unset.", "Top-p is -0.1", "Top-k is not a whole number", "Min-p is not a number", "\"off\" is not true or false",
                     "thinking level is not text", "thinking limit is -1", "\"colour\", \"maxTokens\", which this version does not use", "goes by the file's name"] { expect(said.contains(part), "\(part) in \(said)") }
        for odd in ["{\"sampling\": 4}", "{\"thinking\": []}", "{\"replyFormat\": true}", "{\"systemPrompt\": 5}", "{\"replyFormat\": {\"schema\": 5}}"]
        {
            let read = try PresetFile.read(Data(odd.utf8), fallbackName: "")
            expect(read.values == PresetValues() && read.notes.count == 2 && read.name == "Preset", "\(odd): \(read.notes)")
        }
        expect(fails { _ = try PresetFile.read(Data("{\"systemPrompt\": 1e999}".utf8), fallbackName: "") }.contains("damaged"))
        expect(fails { _ = try PresetFile.read(Data(count: PresetFile.MOST_BYTES + 1), fallbackName: "") }.contains("too big"))
        expectEqual(try PresetFile.read(Data("{\"kind\":\"localise-preset\",\"name\":\"A\",\"systemPrompt\":null,\"sampling\":null,\"thinking\":{\"off\":false}}".utf8), fallbackName: "").notes, [])
    }

    test("Preset files: keys this version does not know survive a change")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        try write("{\"kind\":\"localise-preset\",\"version\":1,\"name\":\"Hand\",\"note\":\"mine\",\"sampling\":{\"temperature\":0.5,\"mirostat\":2},\"replyFormat\":{\"extra\":1}}", "Hand.json", store)
        let changed = try store.update(try store.rename(store.list().presets[0], to: "Hand two"), values: PresetValues())
        let file = JSONValue.parse(text("Hand two.json", store))
        expectEqual(file?["note"], .string("mine"))
        expectEqual(file?["sampling"], .object(["mirostat": .number(2)]))
        expect(file?["replyFormat"] == nil, "or JSON only would be switched on again")
        expectEqual(store.list().presets.first?.id, changed.id)
        try write("{\"kind\":\"localise-preset\",\"name\":\"High\",\"sampling\":{\"temperature\":9}}", "High.json", store)
        _ = try store.rename(store.list().presets.last!, to: "Higher")
        expect(text("Higher.json", store).contains("9"), "a rename changes only the name")
    }

    test("Preset files: two of one name, and a file copied in Finder, are both kept and told apart")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        let preset = try store.create(name: "Careful", values: full)
        try FileManager.default.copyItem(at: preset.file!, to: store.folder.appendingPathComponent("Careful copy.json"))
        let both = store.list().presets
        expectEqual(both.map(\.name), ["Careful", "Careful"])
        expectEqual(Set(both.map(\.id)).count, 2)
        expectEqual(both.first { $0.id == preset.id }?.file?.lastPathComponent, "Careful.json", "the original keeps its id")
        expectEqual(store.list(), store.list(), "the copy's own is the same every time")
        let copy = both.first { $0.id != preset.id }!
        try store.update(copy, values: PresetValues())
        expectEqual(store.list().presets.first { $0.id == copy.id }?.values, PresetValues())
        expectEqual(store.list().presets.first { $0.id == preset.id }, preset)
    }

    test("Preset files: export and import, on this Mac and another")
    {
        let store = PresetStore(folder: temporaryFolder("presets"))
        let away = temporaryFolder("elsewhere")
        let preset = try store.create(name: "Careful", values: full)
        let file = away.appendingPathComponent("out.json")
        try store.export(preset, to: file)
        expect(fails { try store.export(preset, to: store.folder.appendingPathComponent("Broken.json")) }.contains("Choose another place"))
        expectEqual(try store.importFile(file), "You already have Careful.")

        let other = PresetStore(folder: temporaryFolder("presets"))
        expectEqual(try other.importFile(file), "Imported Careful.")
        expectEqual(other.list().presets.first?.id, preset.id, "a chat copied along finds it")
        expectEqual(other.list().presets.first?.values, full)

        _ = try store.update(preset, values: PresetValues())
        expectEqual(try store.importFile(file), "Imported as Careful 2, because you have another Careful.")
        expectEqual(store.list().presets.map(\.name), ["Careful", "Careful 2"])
        expectEqual(Set(store.list().presets.map(\.id)).count, 2)

        try Data("{\"name\":\"Odd\",\"sampling\":{\"temperature\":9},\"x\":1}".utf8).write(to: file)
        let said = try store.importFile(file)
        expect(said.hasPrefix("Imported Odd. Temperature is 9") && said.contains("\"x\""), said)
        let count = files(store).count
        try Data("{\"kind\":\"localise-preset\",\"version\":9}".utf8).write(to: file)
        expectEqual(fails { _ = try store.importFile(file) }, "out.json was not imported: it was made by a newer version of Localise.")
        expectEqual(fails { _ = try store.importFile(away.appendingPathComponent("gone.json")) }, "gone.json was not imported: it could not be opened.")
        expectEqual(files(store).count, count)
    }

    test("Preset words: what is set, and what the loaded model cannot do")
    {
        var values = full
        expectEqual(PresetWords.summary(values), "Sets the instructions, temperature 0.2, top-k 20, JSON with a schema, thinking high, thinking limit 3,000 tokens. The rest uses the model's settings in this panel.")
        expectEqual(PresetWords.summary(PresetValues()), "Sets nothing. Everything uses the model's settings in this panel.")
        let levels = ThinkingLevels(template: "reasoning_effort not in ('low', 'max')")
        func note(thinks: Bool = true, levels: ThinkingLevels? = levels, canSwitch: Bool = true, canLimit: Bool = true) -> String?
        {
            PresetWords.unheeded(values, model: "Heron", thinks: thinks, levels: levels, canSwitch: canSwitch, canLimit: canLimit)
        }
        expectEqual(note(), "Heron does not have the thinking level High, so it thinks as it usually does.")
        expect(levels?.request("high") == [:], "and the word is not sent")
        expect(note(thinks: false)?.contains("does not think before") == true)
        values.thinkingLevel = "max"
        expect(note() == nil)
        expect(note(canLimit: false)?.contains("cannot limit") == true)
        values.thinkingOff = true
        expect(note() == nil && note(thinks: false) == nil && note(canSwitch: false)?.contains("still does") == true)
        expect(PresetWords.reading(tokens: 12034, prompt: false, tools: true).contains("with other tools"))
        expect(PresetWords.reading(tokens: 12034, prompt: true).contains("about 12,000 tokens"))
    }
}

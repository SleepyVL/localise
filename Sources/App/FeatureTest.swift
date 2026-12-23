import Foundation

//Run with: LOCALISE_HOME=<folder> Localise --self-test features <document> <question> <word in the answer>

@MainActor
enum FeatureTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    static func run(_ state: AppState, arguments: [String]) async
    {
        guard arguments.count == 3 else { return check(false, "usage: --self-test features <document> <question> <word in the right answer>") }
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "a model is in the models folder") }
        let before = state.modelSettings(model.id)
        await state.load(model)
        guard let loaded = state.loadedModel else { return check(false, "the model loaded: \(state.loadState)") }
        check(true, "loaded \(loaded.displayName) with \(loaded.contextLength) tokens")
        await json(state)
        await preset(state)
        await document(state, file: arguments[0], question: arguments[1], expected: arguments[2])
        state.unload()
        state.updateModelSettings(model.id) { $0 = before }
    }

    private static func json(_ state: AppState) async
    {
        state.newConversation()
        state.setJSONOnly(true)
        //Not in alphabetical order, to check the order is kept
        state.setSchema(#"{"type": "object", "properties": {"title": {"type": "string"}, "planets": {"type": "array", "minItems": 3, "maxItems": 3, "items": {"type": "object", "properties": {"name": {"type": "string"}, "moons": {"type": "integer"}}, "required": ["name", "moons"], "additionalProperties": false}}}, "required": ["title", "planets"], "additionalProperties": false}"#)
        check(state.schemaProblem == nil, "the schema can be used")
        let reply = await SelfTest.ask(state, "Name three planets of our solar system and how many moons each has.").reply
        SelfTest.describe(reply)
        guard let answer = reply.last(where: { $0.role == .assistant }) else { return check(false, "there is a reply") }
        check(answer.error == nil && answer.isJSON == true, "with JSON only the whole reply is JSON")
        let planets = JSONValue.parse(answer.content)?["planets"]?.arrayValue ?? []
        check(planets.count == 3 && planets.allSatisfy { $0["name"]?.stringValue != nil && $0["moons"]?.wholeNumber != nil }, "and it has the shape of the schema")
        let (title, list) = (answer.content.range(of: "\"title\""), answer.content.range(of: "\"planets\""))
        check(title != nil && list != nil && title!.lowerBound < list!.lowerBound, "with the fields in the schema's order")
        print("      thought first: \((answer.reasoning ?? "").isEmpty ? "no" : "yes")")
    }

    private static func preset(_ state: AppState) async
    {
        var values = PresetValues()
        values.systemPrompt = "Answer every question in French, whatever language it is asked in."
        values.sampling = SamplingSettings(temperature: 0.2, topK: 20)
        let name = "Self-test \(UUID().uuidString.prefix(8))"
        guard let preset = try? state.presetStore.create(name: name, values: values) else { return check(false, "a preset is saved") }
        defer
        {
            try? state.presetStore.delete(preset)
            state.refreshPresets()
        }
        state.refreshPresets()
        state.newConversation()
        state.pickPreset(preset)
        check(state.current?.preset?.id == preset.id && state.chosenSampling.temperature == 0.2 && state.chosenSampling.topK == 20, "the chat has the preset's values")
        let question = "What colour is the sky on a clear day? One short sentence."
        let french = await SelfTest.ask(state, question).reply
        SelfTest.describe(french)
        check(french.last?.error == nil && french.last?.content.lowercased().contains("bleu") == true, "the model heeds the preset's system prompt")
        state.newConversation()
        let plain = await SelfTest.ask(state, question).reply
        SelfTest.describe(plain)
        check(plain.last?.content.lowercased().contains("blue") == true, "and another chat is answered as before")
    }

    private static func document(_ state: AppState, file: String, question: String, expected: String) async
    {
        state.newConversation()
        let started = Date()
        state.add([.file(URL(fileURLWithPath: file))])
        _ = await SelfTest.wait(120) { state.documentsReading.isEmpty && (!state.attachedDocuments.isEmpty || state.documentNotice != nil) }
        guard let waiting = state.attachedDocuments.first else { return check(false, "the document was read: \(state.documentNotice ?? "nothing said")") }
        check(true, String(format: "\(waiting.facts.extent), \(waiting.text.words) words, read in %.1f s", Date().timeIntervalSince(started)))
        state.draft.text = question
        state.submit()
        _ = await SelfTest.wait(60) { state.isGenerating || state.documentAdvice?.asked == true }
        if let advice = state.documentAdvice, advice.asked
        {
            check(!state.isGenerating && !state.draft.text.isEmpty && state.attachedDocuments.count == 1, "too long: \(advice.fit.needed) tokens for \(advice.fit.context), so nothing was sent and nothing was lost")
            guard let longer = advice.longer else { return check(false, "a longer context is offered") }
            check(longer > advice.fit.needed, "\(longer) is offered. \(advice.reading ?? "No reading time is known yet.")")
            state.loadLonger(longer, thenSend: true)
            check(await SelfTest.wait(240) { state.isGenerating }, "loaded with \(state.loadedModel?.contextLength ?? 0), and the message went off by itself")
        }
        await finish(state)
        guard let first = state.current?.messages.last, first.role == .assistant else { return check(false, "the document was answered") }
        SelfTest.describe([first])
        print(String(format: "      %d tokens read, first word after %.0f s", first.stats?.promptTokens ?? 0, (first.stats?.timeToFirstTokenMS ?? 0) / 1000))
        check(first.error == nil && first.content.localizedCaseInsensitiveContains(expected), "the answer comes from the document: \(expected)")

        state.draft.text = "In one sentence, what is this document about?"
        state.submit()
        _ = await SelfTest.wait(10) { state.isGenerating }
        await finish(state)
        guard let second = state.current?.messages.last, second.id != first.id else { return check(false, "a second question is answered") }
        SelfTest.describe([second])
        let (read, kept) = (second.stats?.promptTokens ?? 0, second.stats?.cachedTokens ?? 0)
        check(second.error == nil && !second.content.isEmpty && kept > read * 10, "the second question did not read it again: \(read) tokens read, \(kept) kept")
    }

    private static func finish(_ state: AppState) async
    {
        _ = await SelfTest.wait(1800) { !state.isGenerating }
    }
}

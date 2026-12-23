import AppKit

//Run with: LOCALISE_HOME=<folder from Tests/stub_engine.py> Localise --self-test window controls

@MainActor
enum ReplyControlsTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }
    private static func pause(_ seconds: Double) async { await WindowTest.pause(seconds) }

    //The latest request, as the engine got it
    private static func sent() -> JSONValue?
    {
        (try? Data(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt.body"))).flatMap { JSONValue.parse($0) }
    }

    private static func views<Kind: NSView>(_ kind: Kind.Type, in view: NSView?) -> [Kind]
    {
        guard let view else { return [] }
        return (view as? Kind).map { [$0] } ?? view.subviews.flatMap { views(kind, in: $0) }
    }

    private static func panelToEnd(_ window: NSWindow)
    {
        guard let slider = views(NSSlider.self, in: window.contentView).last, let scroll = slider.enclosingScrollView, let page = scroll.documentView else { return }
        let end = max(0, page.frame.height - scroll.documentVisibleRect.height)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: page.isFlipped ? end : 0))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private static func ask(_ text: String, _ window: NSWindow, _ state: AppState) async
    {
        window.makeFirstResponder(WindowTest.firstTextView(in: window.contentView))
        _ = WindowTest.type(text, in: window)
        _ = await SelfTest.wait(5) { state.isGenerating }
        await WindowTest.finishReply(state, seconds: 30)
        await pause(0.4)
    }

    private static func bothLooks(_ window: NSWindow, _ state: AppState, _ name: String) async
    {
        let before = (NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        for (look, word) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")]
        {
            NSApp.appearance = NSAppearance(named: look)
            await pause(0.2)
            if state.jsonOnly { panelToEnd(window) }
            await pause(0.3)
            WindowTest.shot(window, "controls-\(name)-\(word)")
        }
        (NSApp.appearance, state.settings.forceDark) = before
        await pause(0.2)
    }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        guard let model = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }), let screen = window.screen?.visibleFrame else
        {
            check(false, "the pretend model is there: make the data folder with Tests/stub_engine.py first")
            return
        }
        window.setFrame(NSRect(x: screen.minX + 20, y: screen.minY + 20, width: min(screen.width - 40, 1280), height: min(screen.height - 40, 1000)), display: true)
        for chat in state.conversations { state.deleteConversation(chat.id) }
        state.settings.perModel = [:]
        (state.settings.showInspector, state.settings.showAdvanced) = (true, true)
        state.selectedModelID = model.id
        state.screen = .chat
        await state.load(model)
        guard await SelfTest.wait(20, until: { state.loadedModel != nil }) else { return check(false, "the pretend model loaded") }
        _ = await SelfTest.wait(5) { state.samplingDefaults != nil }

        //Nothing chosen, so nothing is sent
        let first = state.newConversation().id
        await ask("Say pineapple", window, state)
        let names = ["temperature", "top_p", "top_k", "min_p", "repeat_penalty", "response_format"]
        check(sent()?["messages"] != nil && names.allSatisfy { sent()?[$0] == nil }, "at rest none of the reply controls is sent")
        let shown = SamplingKey.allCases.map { key in key.figure(state.samplingInEffect(key, for: model.id).value ?? -1) }
        check(shown == ["0.60", "0.95", "20", "Off", "1.05"], "the model's own values are shown: \(shown.joined(separator: ", "))")
        await bothLooks(window, state, "1-rest")

        let sliders = views(NSSlider.self, in: window.contentView)
        check(sliders.count >= 5, "there are five sliders (\(sliders.count))")

        //Values at the limits and past them
        for (key, value) in [(SamplingKey.topK, 1e9), (.minP, -4), (.repeatPenalty, 0), (.temperature, .nan)] { state.setSampling(key, value, for: model.id) }
        await ask("Say pineapple", window, state)
        check(sent()?["top_k"] == .number(1000) && sent()?["min_p"] == .number(0) && sent()?["repeat_penalty"] == .number(0.5) && sent()?["temperature"] == nil,
              "values too large and too small are sent as the nearest the engine takes, and one that is no number is not sent")

        await style(window, state, model)

        state.updateCurrent { $0.sampling = SamplingSettings(topK: 5, minP: 0.1) }
        check(state.samplingInEffect(.topK, for: model.id).source == .chat && state.samplingInEffect(.repeatPenalty, for: model.id).source == .model, "the chat's own value is the one in effect")
        state.setSampling(.topK, 7, for: model.id)
        check(state.current?.sampling?.topK == 7 && state.modelSettings(model.id).topK == 1000, "the slider changes the chat's value and leaves the model's alone")
        await ask("Say pineapple", window, state)
        check(sent()?["top_k"] == .number(7) && sent()?["min_p"] == .number(0.1), "and that is what is sent")
        await bothLooks(window, state, "2-chat-values")
        for key in state.samplingToReset(for: model.id) { state.setSampling(key, nil, for: model.id) }
        check(state.current?.sampling == nil && state.modelSettings(model.id).topK == 1000, "Reset takes away the chat's values first, and the model's choice shows again")
        for key in state.samplingToReset(for: model.id) { state.setSampling(key, nil, for: model.id) }
        check(state.modelSettings(model.id).sampling == SamplingSettings() && state.samplingToReset(for: model.id).isEmpty, "a second Reset takes away the model's")

        //The engine takes no tools with JSON only
        let skill = AppInfo.skillsFolder.appendingPathComponent("order-code", isDirectory: true)
        try? FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        try? "---\nname: order-code\ndescription: Knows the order code\n---\nThe code for today is 7.".write(to: skill.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        state.refreshSkills()
        state.settings.enabledSkills = ["order-code"]
        await ask("Say pineapple", window, state)
        check(sent()?["tools"] != nil, "with a skill on, its tool is sent")
        state.setJSONOnly(true)
        await pause(0.3)
        await ask("Plan a trip", window, state)
        check(sent()?["tools"] == nil && sent()?["response_format"]?["json_schema"]?["schema"]?["type"] == .string("object"), "JSON only is sent, without the tool")
        check(sent().map { !String(decoding: $0.data(), as: UTF8.self).contains("order-code") } == true, "and the model is not told of a skill it cannot open")
        check(state.current?.messages.last?.isJSON == true && state.current?.messages.last?.error == nil, "the reply is JSON")
        await bothLooks(window, state, "3-json")

        let editors = views(CodeEditor.CodeView.self, in: window.contentView)
        check(editors.count == 1, "the schema has a box")
        if let editor = editors.first
        {
            window.makeFirstResponder(editor)
            await pause(0.2)
            editor.insertText("{\"type\": \"object\", \"properties\": {\"zebra\": {\"type\": \"strin", replacementRange: editor.selectedRange())
            await pause(0.3)
            check(editor.string.contains("\"") && !editor.string.contains("\u{201C}"), "its quotes stay straight")
            check(state.schemaProblem != nil && state.editingSchema, "half a schema is a problem, but nobody is told off while typing")
            WindowTest.shot(window, "controls-4-typing")
            let count = state.current?.messages.count
            let before = sent()
            await ask("This must not go", window, state)
            check(state.current?.messages.count == count && sent() == before, "nothing is sent with half a schema")
            check((WindowTest.firstTextView(in: window.contentView)?.string ?? "") == "This must not go", "and the message is still in the box")
            await bothLooks(window, state, "5-bad-schema")
            state.regenerate()
            if let mine = state.current?.messages.first(where: { $0.role == .user }) { state.edit(messageID: mine.id, newText: "Changed") }
            check(!state.isGenerating && state.current?.messages.count == count, "neither Regenerate nor an edit gets round it")
            if let composer = WindowTest.firstTextView(in: window.contentView)
            {
                composer.selectAll(nil)
                composer.delete(nil)
            }
            state.setJSONOnly(false)
            check(state.schemaProblem == nil, "switched off, the schema is no matter")
            state.setJSONOnly(true)
            check(state.current?.replyFormat?.schema?.contains("strin") == true, "and it is there again when switched back on")
            state.setSchema("{\"type\": \"object\", \"properties\": {\"zebra\": {\"type\": \"string\", \"format\": \"email\"}, \"apple\": {\"type\": \"integer\"}}}")
            await pause(0.3)
            check(editor.string.contains("apple"), "a schema put in from elsewhere shows in the box")
        }
        await ask("Plan another", window, state)
        let raw = (try? String(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt.body"), encoding: .utf8)) ?? ""
        check(raw.contains("{\"zebra\":{\"type\":\"string\",\"format\":\"email\"},\"apple\""), "the schema goes out with its fields in the order they were typed")
        await bothLooks(window, state, "6-schema")

        state.regenerate()
        await WindowTest.finishReply(state, seconds: 30)
        check(sent()?["response_format"] != nil && state.current?.messages.last?.isJSON == true, "Regenerate asks for JSON again")
        if let mine = state.current?.messages.last(where: { $0.role == .user })
        {
            state.edit(messageID: mine.id, newText: "Please ignore the format")
            await WindowTest.finishReply(state, seconds: 30)
            await pause(0.4)
            check(sent()?["response_format"] != nil && state.current?.messages.last?.isJSON == false, "an edit does too, and a reply that is not JSON is found out")
            await bothLooks(window, state, "7-not-json")
        }

        window.makeFirstResponder(WindowTest.firstTextView(in: window.contentView))
        _ = WindowTest.type("A long list please", in: window)
        _ = await SelfTest.wait(5) { (state.live.message?.content.count ?? 0) > 100 }
        WindowTest.shot(window, "controls-8-writing")
        state.newConversation()
        await pause(0.3)
        check(!state.jsonOnly && state.schemaProblem == nil && state.currentID != first, "a new chat has no format")
        state.setSampling(.topK, 3, for: model.id)
        state.setJSONOnly(true)
        state.setJSONOnly(false)
        check(state.isGenerating, "the other chat's reply is still being written")
        state.currentID = first
        await pause(0.3)
        check(state.jsonOnly && state.current?.replyFormat?.schema?.contains("zebra") == true, "the first chat still has its format")
        state.stopGenerating()
        _ = await SelfTest.wait(5) { !state.isGenerating }
        await pause(0.4)
        check(state.current?.messages.last?.notJSONNote?.contains("cut short") == true, "stopped part of the way, the reply says that its JSON is not complete")
        WindowTest.shot(window, "controls-9-stopped")

        await withPresets(window, state, model)

        var small = window.frame
        small.size = NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
        window.setFrame(small, display: true)
        await pause(0.4)
        await bothLooks(window, state, "10-smallest")
        check((window.contentView?.frame.width ?? .infinity) <= small.width + 1, "the content fits the smallest window")
    }

    private static func style(_ window: NSWindow, _ state: AppState, _ model: LocalModel) async
    {
        let before = state.modelSettings(model.id)
        check(state.replyStyle == .own, "with no temperature chosen the style is the model's own")
        state.setStyle(.exact)
        await ask("Say pineapple", window, state)
        check(sent()?["temperature"] == .number(ReplyStyle.EXACT_TEMPERATURE) && sent()?["top_k"] == .number(1000), "Exact sends its temperature and leaves the rest alone")
        check(state.modelSettings(model.id) == before && state.replyStyle == .exact, "it is this chat's, not the model's")
        state.setStyle(.creative)
        await ask("Say pineapple", window, state)
        check(sent()?["temperature"] == .number(ReplyStyle.CREATIVE_TEMPERATURE), "Creative sends its own")
        state.setSampling(.temperature, 0.7, for: model.id)
        check(state.replyStyle == nil && state.current?.sampling?.temperature == 0.7, "a temperature moved by hand is shown as custom and kept")
        await pause(0.3)
        WindowTest.shot(window, "controls-style-custom")
        state.setStyle(.own)
        await ask("Say pineapple", window, state)
        check(sent()?["temperature"] == nil && state.current?.sampling == nil && state.replyStyle == .own, "Model's own sends no temperature again")
        state.setSampling(.temperature, 0.7, for: model.id)
        check(state.replyStyle == nil && state.modelSettings(model.id).temperature == 0.7, "one chosen for the model is custom too")
        for _ in 0..<2 { state.setStyle(.own) }
        check(state.modelSettings(model.id).temperature == 0.7 && !state.modelDecidesStyle, "Model's own never takes it from the other chats")
        await pause(0.3)
        WindowTest.shot(window, "controls-style-model")
        state.setStyle(.exact)
        check(state.replyStyle == .exact && state.modelSettings(model.id).temperature == 0.7, "a style for this chat still goes before it")
        state.setStyle(.own)
        for style in [ReplyStyle.exact, .creative]
        {
            state.updateModelSettings(model.id) { $0.temperature = style.temperature }
            await pause(0.3)
            check(state.replyStyle == style && WindowTest.says("set for every chat with this model", in: window), "\(style.name) that comes from the model is lit, and it says so")
        }
        WindowTest.shot(window, "controls-style-lit-model")
        check(WindowTest.pressRow("Clear it for this model", in: window) && state.modelSettings(model.id) == before && state.replyStyle == .own, "the button that says so clears it")

        let temperature = state.settings.temperature
        state.settings.temperature = 0.6
        state.setStyle(.own)
        check(state.settings.temperature == 0.6 && !state.modelDecidesStyle, "nor is one in Settings touched")
        await pause(0.3)
        WindowTest.shot(window, "controls-style-settings")
        check(WindowTest.pressRow("Change it in Settings", in: window) && state.screen == .settings, "and the note leads there")
        state.settings.temperature = temperature
        state.screen = .chat
        await pause(0.3)
    }

    private static func withPresets(_ window: NSWindow, _ state: AppState, _ model: LocalModel) async
    {
        let first = state.currentID
        state.settings.enabledSkills = []
        state.updateModelSettings(model.id) { $0.sampling = SamplingSettings(minP: 0.2) }
        var values = PresetValues()
        values.sampling = SamplingSettings(temperature: 0.3, topK: 12)
        values.replyFormat = ReplyFormat(schema: "{\"type\": \"object\", \"properties\": {\"pear\": {\"type\": \"string\"}}}")
        guard let preset = try? state.presetStore.create(name: "Controls", values: values) else { return check(false, "a preset was made") }
        let broken = "{\"kind\": \"localise-preset\", \"version\": 1, \"name\": \"Broken\", \"replyFormat\": {\"schema\": \"{\\\"type\\\": \\\"objekt\\\"}\"}}"
        try? broken.write(to: AppInfo.presetsFolder.appendingPathComponent("Broken.json"), atomically: true, encoding: .utf8)
        state.refreshPresets()
        state.newConversation()
        state.pickPreset(preset)
        await pause(0.3)
        check(state.jsonOnly && state.samplingInEffect(.topK, for: model.id) == (12, .chat) && state.samplingInEffect(.minP, for: model.id) == (0.2, .model),
              "a preset switches JSON only on and fills the controls it sets; the rest stay the model's")
        await ask("Plan a trip", window, state)
        check(sent()?["top_k"] == .number(12) && sent()?["min_p"] == .number(0.2) && sent()?["response_format"]?["json_schema"]?["schema"]?["properties"]?["pear"] != nil, "and all of it is sent")
        check(state.presetStanding?.changed == false, "the chat matches its preset")

        state.setSampling(.topK, 30, for: model.id)
        state.setSampling(.repeatPenalty, 1.3, for: model.id)
        state.setSampling(.minP, 0.4, for: model.id)
        await ask("Plan a trip", window, state)
        check(state.presetStanding?.changed == true, "moving a slider marks the preset as changed")
        check(sent()?["top_k"] == .number(30) && sent()?["repeat_penalty"] == .number(1.3) && sent()?["min_p"] == .number(0.4), "what is sent changes, for the values the preset sets and those it does not")
        check(state.modelSettings(model.id).sampling == SamplingSettings(minP: 0.2), "and what was chosen for the model does not")
        WindowTest.shot(window, "controls-11-preset-changed")
        state.putPresetBack()
        await pause(0.6)
        let replace = views(NSButton.self, in: window.attachedSheet?.contentView).first { $0.title == "Replace" }
        check(replace != nil && state.current?.sampling?.topK == 30, "Put back asks before the changes go")
        replace?.performClick(nil)
        await pause(0.6)
        await ask("Plan a trip", window, state)
        check(state.presetStanding?.changed == false && sent()?["top_k"] == .number(12) && sent()?["min_p"] == .number(0.2) && sent()?["repeat_penalty"] == nil, "Put back restores what the preset says, and that is sent")

        state.setSampling(.minP, nil, for: model.id)
        check(state.modelSettings(model.id).minP == nil && state.presetStanding?.changed == false, "taking away a value the preset leaves unset takes away the model's")

        guard let bad = state.presets.first(where: { $0.name == "Broken" }) else { return check(false, "the preset with a bad schema is in the list") }
        state.pickPreset(bad)
        await pause(0.3)
        check(state.schemaProblem?.contains("objekt") == true, "a bad schema from a preset's file is found out: \(state.schemaProblem ?? "no problem")")
        let count = state.current?.messages.count
        await ask("This must not go", window, state)
        check(state.current?.messages.count == count, "and nothing is sent with it")
        WindowTest.shot(window, "controls-12-preset-bad-schema")
        if let composer = WindowTest.firstTextView(in: window.contentView)
        {
            composer.selectAll(nil)
            composer.delete(nil)
        }
        state.pickPreset(nil)
        check(!state.jsonOnly && state.schemaProblem == nil && state.current?.sampling == nil, "None puts the chat back as it was")
        state.currentID = first
        await pause(0.3)
    }
}

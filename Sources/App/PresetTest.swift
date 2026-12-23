import AppKit

//Run with: LOCALISE_HOME=<folder from Tests/stub_engine.py> Localise --self-test window presets

@MainActor
enum PresetTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }
    private static func pause(_ seconds: Double) async { await WindowTest.pause(seconds) }

    private static var window: NSWindow!
    private static var state: AppState!
    private static var folder: URL { AppInfo.presetsFolder }

    @discardableResult
    private static func choose(_ title: String, in submenu: String? = nil) async -> Bool
    {
        var menu = PresetMenu.shared.build(state)
        if let submenu { menu = menu.items.first { $0.title == submenu }?.submenu ?? NSMenu() }
        let index = menu.items.firstIndex { $0.title == title && $0.isEnabled }
        if let index { menu.performActionForItem(at: index) }
        await pause(0.5)
        return index != nil
    }

    private static func ticked() -> String { PresetMenu.shared.build(state).items.filter { $0.state == .on }.map(\.title).joined(separator: ",") }

    //Return or Escape
    private static func press(_ characters: String, _ code: UInt16) async
    {
        guard let sheet = window.attachedSheet, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                          windowNumber: sheet.windowNumber, context: nil, characters: characters,
                                                                          charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        if !sheet.performKeyEquivalent(with: event) { sheet.sendEvent(event) }
        await pause(0.6)
    }

    private static func type(_ text: String)
    {
        guard let editor = window.attachedSheet?.firstResponder as? NSTextView else { return check(false, "the name has the cursor") }
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
    }

    private static func click(_ title: String) async
    {
        func find(_ view: NSView?) -> NSButton?
        {
            guard let view else { return nil }
            if let button = view as? NSButton, button.title == title { return button }
            return view.subviews.lazy.compactMap { find($0) }.first
        }
        let button = find(window.attachedSheet?.contentView)
        check(button != nil, "the question has the button \(title)")
        button?.performClick(nil)
        await pause(0.6)
    }

    private static func words(_ view: NSView?) -> String
    {
        guard let view else { return "" }
        return ([(view as? NSTextField)?.stringValue ?? ""] + view.subviews.map { words($0) }).filter { !$0.isEmpty }.joined(separator: " | ")
    }

    //Returns the request as the engine got it
    private static func sent(_ text: String) async -> String
    {
        state.send(text)
        _ = await SelfTest.wait(10) { !state.isGenerating }
        await pause(0.2)
        return (try? String(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt.body"), encoding: .utf8)) ?? ""
    }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        (Self.window, Self.state) = (window, state)
        guard let model = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }), let main = state.engine else
        {
            return check(false, "the pretend model is there: make the data folder with Tests/stub_engine.py first")
        }
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown && state.otherEngineHelp.count == state.enginePool.companions(of: main).count }
        guard let screen = window.screen?.visibleFrame else { return }
        window.setFrame(NSRect(x: screen.minX + 20, y: screen.minY + 20, width: min(screen.width - 40, 1280), height: min(screen.height - 40, 820)), display: true)
        state.selectedModelID = model.id
        state.settings.perModel = [:]
        (state.settings.showInspector, state.settings.showAdvanced) = (true, true)
        state.screen = .chat
        state.newConversation()
        await pause(0.5)
        WindowTest.shot(window, "presets-1-none")
        check(ticked() == "None", "a new chat has no preset")

        await state.load(model)
        guard state.loadedModel != nil else { return check(false, "the model loaded") }
        _ = await SelfTest.wait(20) { !state.warmingUp }

        await saving()
        await sending()
        await changing(model)
        await losing()
        await files()
        await reading()
        await opening()
        await looks()
    }

    private static func saving() async
    {
        let first = state.currentID
        state.setSystemPrompt("Check every claim, and say how sure you are.")
        state.updateModelSettings(state.loadedModel?.modelID ?? "") { $0.temperature = 0.2 }
        await choose("Save as New…")
        check(window.attachedSheet != nil, "Save as New asks for a name")
        await press("\r", 36)
        check(window.attachedSheet != nil && state.presets.isEmpty, "Return with no name saves nothing")
        type("Careful reviewer")
        await pause(0.3)
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-2-save") }
        await press("\r", 36)
        check(window.attachedSheet == nil && state.presets.map(\.name) == ["Careful reviewer"], "Return saves it")
        check(state.presets.first?.values.sampling == SamplingSettings(temperature: 0.2), "with the temperature chosen for the model, which the chat was using")
        check(ticked() == "Careful reviewer" && state.presetStanding?.changed == false, "the chat is on it and matches it")
        state.updateModelSettings(state.loadedModel?.modelID ?? "") { $0.temperature = nil }

        await choose("Save as New…")
        type("careful reviewer")
        await pause(0.3)
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-3-name-taken") }
        await press("\r", 36)
        check(window.attachedSheet != nil && state.presets.count == 1, "a name that is taken is refused")
        await press("\u{1B}", 53)
        check(window.attachedSheet == nil, "Escape closes it")

        state.setThinkingLevel("low")
        await pause(0.3)
        check(state.presetStanding?.changed == true, "another thinking level makes it Changed")
        WindowTest.shot(window, "presets-4-changed")
        state.setThinkingLevel("high")
        check(state.presetStanding?.changed == false, "the model's usual level is the same as none")
        check(state.currentID == first, "still the same chat")
    }

    private static func sending() async
    {
        await choose("None")
        check(window.attachedSheet == nil, "nothing was changed, so None does not ask")
        check(state.current?.systemPrompt?.hasPrefix("Check") == true, "None gives the chat back what it had before")
        state.setSystemPrompt("")
        state.updateCurrent { $0.preset = nil }
        let plain = await sent("Hello there")
        check(plain.contains("Hello there") && !plain.contains("temperature") && !plain.contains("system"), "without a preset nothing of one is sent")

        var chat = state.current!
        chat.messages = []
        state.updateCurrent { $0 = chat }
        await choose("Careful reviewer")
        let given = await sent("Hello there")
        check(given.contains("\"temperature\":0.2") && given.contains("Check every claim"), "the preset's values are sent")
        check(!given.contains("top_p") && !given.contains("top_k") && !given.contains("reasoning_effort"), "and nothing for what it does not set")
        await choose("None")
        chat = state.current!
        chat.messages = []
        chat.countStale = nil
        state.updateCurrent { $0 = chat }
        let again = await sent("Hello there")
        check(again == plain, "back on None the engine gets the same bytes as before the preset")
    }

    private static func changing(_ model: LocalModel) async
    {
        await choose("Careful reviewer")
        let other = state.currentID
        state.updateCurrent { $0.title = "Other chat" }
        _ = state.newConversation()
        await choose("Careful reviewer")
        state.setSystemPrompt("Be quick about it.")
        await choose("None")
        check(window.attachedSheet != nil && state.current?.systemPrompt == "Be quick about it.", "leaving with changes asks first")
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-5-replace") }
        await click("Cancel")
        check(state.current?.systemPrompt == "Be quick about it.", "Cancel keeps them")
        await choose("Update Careful reviewer")
        check(state.presetStanding?.changed == false && state.presets.first?.values.systemPrompt == "Be quick about it.", "Update puts them in the preset")
        state.currentID = other
        await pause(0.4)
        check(state.current?.systemPrompt?.hasPrefix("Check every") == true && state.presetStanding?.newer == true, "the other chat keeps what it was given, and says the preset has changed")
        WindowTest.shot(window, "presets-6-newer")
        await choose("Careful reviewer")
        check(window.attachedSheet == nil && state.current?.systemPrompt == "Be quick about it.", "picking it again takes the new one")

        await choose("Careful reviewer…", in: "Rename")
        type("Quick reviewer")
        await press("\r", 36)
        check(state.presetStanding?.name == "Quick reviewer" && FileManager.default.fileExists(atPath: folder.appendingPathComponent("Quick reviewer.json").path), "a rename shows in the chat and on the file")
    }

    private static func losing() async
    {
        await choose("Quick reviewer…", in: "Delete")
        check(words(window.attachedSheet?.contentView).contains("2 chats use it."), "deleting says how many chats use it")
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-7-delete") }
        await click("Cancel")
        check(state.presets.count == 1, "Cancel deletes nothing")
        let before = state.current
        await choose("Quick reviewer…", in: "Delete")
        await click("Delete")
        check(state.presets.isEmpty && state.current == before, "Delete removes the preset and leaves the chat alone")
        check(state.presetStanding?.onThisMac == false && state.presetStanding?.name == "Quick reviewer" && state.presetStanding?.changed == false, "the chat says the preset is not on this Mac")
        await pause(0.3)
        WindowTest.shot(window, "presets-8-missing")
        let body = await sent("Hello again")
        check(body.contains("Be quick about it."), "and is answered as before")
    }

    private static func files() async
    {
        func write(_ text: String, _ name: String, in place: URL) { try? Data(text.utf8).write(to: place.appendingPathComponent(name)) }
        write("{ \"kind\": \"localise-pre", "Broken.json", in: folder)
        write("{\"kind\":\"localise-preset\",\"version\":7,\"name\":\"Later\"}", "Later.json", in: folder)
        write("{\"kind\":\"localise-preset\",\"name\":\"Hot\",\"sampling\":{\"temperature\":9,\"topK\":40},\"thinking\":{\"level\":\"max\"}}", "Hot.json", in: folder)
        let away = AppInfo.dataFolder.appendingPathComponent("away")
        try? FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        write("{\"kind\":\"localise-preset\",\"name\":\"Hot\",\"colour\":\"red\",\"replyFormat\":{}}", "hot.json", in: away)
        write("{\"kind\":\"localise-preset\",\"name\":\"\(String(repeating: "A very long name ", count: 12))\"}", "long.json", in: away)
        state.refreshPresets()
        check(state.presets.map(\.name) == ["Hot"] && state.presetProblems.count == 2, "files that cannot be used are counted and not listed")
        state.importPresets([away.appendingPathComponent("hot.json"), away.appendingPathComponent("long.json"), away.appendingPathComponent("none.json")])
        check(state.presets.count == 3 && state.presetNotice?.contains("Imported as Hot 2") == true && state.presetNotice?.contains("could not be opened") == true, "an import says what became of each file")
        await choose("Hot")
        await pause(0.4)
        WindowTest.shot(window, "presets-9-files")
        check(state.presetUnheeded?.contains("Maximum") == true, "a level the model does not have is said: \(state.presetUnheeded ?? "nothing")")
        let body = await sent("Hello once more")
        check(!body.contains("reasoning_effort") && !body.contains("temperature") && body.contains("\"top_k\":40"), "neither it nor a temperature of 9 is sent")
        state.presetNotice = nil
        check((try? String(contentsOf: folder.appendingPathComponent("Broken.json"), encoding: .utf8)) == "{ \"kind\": \"localise-pre", "the damaged file is as it was")
    }

    private static func reading() async
    {
        var long = PresetValues()
        long.systemPrompt = "You are a patient tutor."
        _ = try? state.presetStore.create(name: "Tutor", values: long)
        state.refreshPresets()
        _ = await sent("One more")
        check(state.rereadNote == nil, "nothing to say after a reply")
        await choose("Tutor")
        check(state.rereadNote == nil, "a short chat is read again without a word about it")
        await choose("Hot")
        //Pretend it is long, a real one would take minutes
        state.updateCurrent
        { chat in
            for index in chat.messages.indices where chat.messages[index].stats != nil { chat.messages[index].stats?.promptTokens = 12000 }
        }
        await choose("Tutor")
        check(state.rereadNote?.contains("about 12,") == true, "a long one says so: \(state.rereadNote ?? "nothing")")
        await pause(0.3)
        WindowTest.shot(window, "presets-10-read-again")
        await choose("Hot")
        check(state.rereadNote == nil, "and stops saying so back on the preset it was read with")
        await choose("Tutor")

        state.send("Hello while you write")
        await pause(0.05)
        await choose("Hot")
        _ = await SelfTest.wait(10) { !state.isGenerating }
        check(state.current?.countStale == true, "a preset picked during a reply does not pass off that reply's count as its own")
        await choose("Tutor")

        await choose("Tutor…", in: "Rename")
        try? Data("{\"kind\":\"localise-preset\",\"id\":\"\(state.currentPreset?.id.uuidString ?? "")\",\"name\":\"Tutor\",\"systemPrompt\":\"You are a patient tutor.\"}".utf8).write(to: folder.appendingPathComponent("Tutor.json"))
        type("Patient tutor")
        await press("\r", 36)
        check(window.attachedSheet != nil, "a file changed meanwhile is not written over")
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-10-changed-outside") }
        await press("\r", 36)
        check(window.attachedSheet == nil && state.presetStanding?.name == "Patient tutor", "and the second time, read again, it is renamed")
    }

    private static func opening() async
    {
        state.togglePanel(.inspector)
        state.settings.showAdvanced = false
        state.screen = .discover
        await pause(0.4)
        var title = ""
        var seen = false
        //The open list holds the main thread, but a timer in common modes still runs
        let timer = Timer(timeInterval: 0.1, repeats: true)
        { timer in
            MainActor.assumeIsolated
            {
                guard let menu = PresetMenu.shared.showing else { return }
                (seen, title) = (true, menu.items.map(\.title).joined(separator: ", "))
                timer.invalidate()
                menu.cancelTracking()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        let handled = WindowTest.press("p", [.command, .option], in: window)
        _ = await SelfTest.wait(5) { seen && PresetMenu.shared.showing == nil }
        timer.invalidate()
        check(handled && seen && state.screen == .chat && state.inspectorVisible && state.settings.showAdvanced, "Opt-Cmd-P shows the panel with Advanced open and opens the list (\(title))")
        WindowTest.refreshMenus()
        check(WindowTest.item("Update Preset")?.isEnabled == false, "Update Preset is greyed out while nothing is changed")
    }

    private static func looks() async
    {
        state.setSystemPrompt("You are a patient tutor. Ask one question at a time.")
        let before = (window.frame, NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        for (name, look) in [("dark", NSAppearance.Name.darkAqua), ("light", .aqua)]
        {
            NSApp.appearance = NSAppearance(named: look)
            await pause(0.5)
            WindowTest.shot(window, "presets-11-\(name)")
            await choose("Save as New…")
            type("Tutor who asks")
            await pause(0.3)
            if let sheet = window.attachedSheet { WindowTest.shot(sheet, "presets-12-save-\(name)") }
            await press("\u{1B}", 53)
        }
        var small = window.frame
        small.size = NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
        window.setFrame(small, display: true)
        await pause(0.4)
        if !state.inspectorVisible { state.togglePanel(.inspector) }
        await pause(0.4)
        WindowTest.shot(window, "presets-13-smallest")
        window.setFrame(before.0, display: true)
        NSApp.appearance = before.1
        state.settings.forceDark = before.2
    }
}

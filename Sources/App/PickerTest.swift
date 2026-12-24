import AppKit

//Run with: LOCALISE_HOME=<folder> Localise --self-test window loading
//Make the folder with: Tests/stub_engine.py --make <folder> dies-loading (and once more with pictures)

@MainActor
enum PickerTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }
    private static func pause(_ seconds: Double) async { await WindowTest.pause(seconds) }

    private static var window: NSWindow!
    private static var state: AppState!
    private static var panel: NSWindow? { PickerWindow.shared.window }
    private static var composer: NSTextView? { WindowTest.firstTextView(in: window.contentView) }

    private static func key(_ characters: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = [], to target: NSWindow?)
    {
        guard let target, let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                                                       windowNumber: target.windowNumber, context: nil, characters: characters,
                                                       charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) else { return }
        if modifiers.contains(.command), target.performKeyEquivalent(with: event) { return }
        target.sendEvent(event)
    }

    private static func down() { key("\u{F701}", 125, [.function, .numericPad], to: panel) }
    private static func up() { key("\u{F700}", 126, [.function, .numericPad], to: panel) }
    private static func enter(_ modifiers: NSEvent.ModifierFlags = []) { key("\r", 36, modifiers, to: panel) }
    private static func escape() { key("\u{1B}", 53, to: panel) }

    private static func openMenu() async
    {
        WindowTest.press("l", in: window)
        _ = await SelfTest.wait(3) { panel != nil }
        await pause(0.4)
    }

    private static func openList() async
    {
        await openMenu()
        state.picker = .list
        await pause(0.4)
    }

    private static func filter(_ words: String) async
    {
        guard let editor = panel?.firstResponder as? NSTextView else { return check(false, "the filter has the cursor") }
        editor.insertText(words, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        await pause(0.2)
    }

    private static func loaded(_ name: String) async -> Bool
    {
        await SelfTest.wait(15) { state.loadedModel?.displayName.hasPrefix(name) == true }
    }

    private static func send(_ text: String) async
    {
        await pause(0.1)
        window.makeFirstResponder(composer)
        _ = WindowTest.type(text, in: window)
        await pause(0.05)
    }

    private static func asked(_ text: String) -> Int { state.conversations.flatMap(\.messages).filter { $0.role == .user && $0.content == text }.count }

    private static func closeModel() async
    {
        state.unload()
        state.draft.text = ""
        _ = await SelfTest.wait(5) { state.loadedModel == nil }
        await pause(0.2)
    }

    private static func way(_ model: LocalModel, _ id: String?) { state.updateModelSettings(model.id) { $0.chooseLayering(id) } }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        (Self.window, Self.state) = (window, state)
        guard let first = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }), let main = state.engine else
        {
            return check(false, "the pretend model is there: make the data folder with Tests/stub_engine.py first")
        }
        for name in ["Other-Two", "Third-Three"]
        {
            let folder = AppInfo.dataFolder.appendingPathComponent("models/stub/\(name)-GGUF")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: first.url, to: folder.appendingPathComponent("\(name)-Q4_K_M.gguf"))
        }
        (state.settings.perModel, state.settings.modelUse, state.settings.lastModelID, state.settings.settingsBeforeOpening) = ([:], [:], nil, false)
        await state.rescanModels().value
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown && state.otherEngineHelp.count == state.enginePool.companions(of: main).count }
        guard let other = state.models.first(where: { $0.fileName.hasPrefix("Other") }) else { return check(false, "the copies are in the list") }
        state.unload()
        state.selectedModelID = nil
        state.screen = .chat
        state.newConversation()
        await pause(0.4)

        if first.pictureReader != nil { await pictures(first, other) }
        else
        {
            await menu(first, other)
            await panelKeys(first, other)
            await waiting(first, other)
        }
        await closeModel()
    }

    private static func menu(_ first: LocalModel, _ other: LocalModel) async
    {
        await openMenu()
        check(panel != nil && panel?.parent === window && state.picker == .menu, "Cmd-L opens the menu under the model bar")
        if let panel { WindowTest.shot(panel, "loading-0-menu") }
        WindowTest.shot(window, "loading-0-window")
        escape()
        check(await SelfTest.wait(2) { panel == nil }, "Escape closes the menu")
        await openMenu()
        enter()
        let opened = await SelfTest.wait(15) { state.loadedModel != nil }
        check(opened && panel == nil, "Return opens the model that is marked: \(state.loadedModel?.displayName ?? "none")")
        let before = state.loadedModel?.modelID
        //What VoiceOver is told
        var spoken: [String] = []
        let say = ModelMenuKeys.say
        ModelMenuKeys.say = { spoken.append($0) }
        let (pointer, rest) = (ModelMenuKeys.pointer, NSPoint(x: 40, y: 40))
        ModelMenuKeys.pointer = { rest }
        await openMenu()
        let keys = PickerWindow.shared.menuKeys
        let start = keys.lit
        keys.point(at: ModelMenu.FIND)
        check(start != nil && keys.lit == start, "a pointer that was at rest where the menu opened does not choose a row")
        ModelMenuKeys.pointer = { NSPoint(x: 41, y: 40) }
        keys.point(at: ModelMenu.FIND)
        check(keys.lit == ModelMenu.FIND, "and once it moves it does")
        ModelMenuKeys.pointer = pointer
        keys.lit = start
        down()
        up()
        await pause(0.2)
        let lit = PickerWindow.shared.menuKeys.lit
        let name = state.models.first { $0.id == lit }.map { state.name(of: $0) } ?? "nothing"
        check(spoken.count == 2 && spoken.last?.hasPrefix(name) == true, "each arrow key has its row read out: \(spoken)")
        PickerWindow.shared.menuKeys.lit = ModelMenu.FIND
        await pause(0.1)
        check(spoken.count == 2, "the pointer does not")
        ModelMenuKeys.say = say
        PickerWindow.shared.menuKeys.lit = lit
        await pause(0.1)
        if let panel { WindowTest.shot(panel, "loading-0-menu-open") }
        enter()
        check(await SelfTest.wait(15) { state.loadedModel != nil && state.loadedModel?.modelID != before }, "with one open, Return switches to the next")

        await openMenu()
        key("o", 31, to: panel)
        await pause(0.5)
        check(state.picker == .list && (panel?.firstResponder as? NSTextView)?.string == "o", "typing goes on to the list and searches it")
        state.closePicker()
        await pause(0.3)

        await openMenu()
        up()
        up()
        var row = ""
        for _ in 0..<12 where state.picker == .menu
        {
            row = PickerWindow.shared.menuKeys.lit ?? ""
            if row == ModelMenu.CLOSE { break }
            down()
            await pause(0.05)
        }
        check(row == ModelMenu.CLOSE, "the arrows reach Close this model (\(row))")
        enter()
        check(await SelfTest.wait(5) { state.loadedModel == nil && panel == nil }, "and Return there closes the model")
        state.selectedModelID = nil
        (state.settings.modelUse, state.settings.lastModelID) = ([:], nil)
        await pause(0.3)
    }

    private static func panelKeys(_ first: LocalModel, _ other: LocalModel) async
    {
        check(state.modelToLoad == nil, "several models and none used yet: there is no last one to load")
        await send("Hello before anything was chosen")
        _ = await SelfTest.wait(3) { panel != nil }
        check(panel != nil && state.draft.text.hasPrefix("Hello before"), "sending then opens the panel and keeps the text")
        state.closePicker()
        await pause(0.3)
        check(panel == nil, "closing it takes the panel away")
        state.draft.text = ""

        state.openAllModels()
        _ = await SelfTest.wait(3) { panel != nil }
        check(state.picker == .list, "Show all models opens the whole list")
        state.closePicker()
        await pause(0.3)

        await openList()
        check(panel != nil && panel?.parent === window, "the list of all models is in the same panel")
        check(panel.map(WindowTest.focusedPrompt)?.hasPrefix("Filter") == true, "the filter has the cursor at once")
        check(NSApp.windows.filter { $0.canBecomeMain }.count == 1, "there is still exactly one main window")
        if let panel { WindowTest.shot(panel, "loading-1-list") }
        escape()
        check(await SelfTest.wait(2) { panel == nil }, "Escape closes it")
        check(window.firstResponder === composer, "the cursor is back in the message box")

        await openList()
        WindowTest.press("l", in: window)
        check(await SelfTest.wait(2) { panel == nil }, "Cmd-L again closes it")

        await openList()
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        check(await SelfTest.wait(2) { panel == nil }, "so does a click in the window behind")

        await openList()
        await filter("other")
        enter()
        check(await loaded("Other"), "typing a name and Return loads it")
        check(panel == nil, "and the panel is gone")
        check(state.settings.modelUse[other.id] != nil, "when it was loaded is remembered")

        await openList()
        if let panel { WindowTest.shot(panel, "loading-2-list-loaded") }
        down()
        up()
        down()
        await pause(0.1)
        enter()
        check(await loaded("Third"), "Down and Return switch to the second of the others in one go")
        check(state.selectedModelID == state.loadedModel?.modelID, "it is the one in the bar")

        await openList()
        enter()
        check(await loaded("Other"), "Cmd-L and Return go back to the one used before")

        await openList()
        await filter("moe")
        let stubID = first.id
        enter(.option)
        check(await SelfTest.wait(2) { state.picker == .settings(modelID: stubID, fromList: true) }, "Option and Return open a model's settings: \(String(describing: state.picker))")
        await pause(0.4)
        check(state.loadedModel?.modelID == other.id && state.selectedModelID == other.id, "nothing has been loaded or changed yet")
        if let editor = panel?.firstResponder as? NSTextView
        {
            editor.insertText("6k", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            await pause(0.3)
            check(state.modelSettings(first.id).contextLength == 6144, "a context typed as \"6k\" counts as it is typed: \(String(describing: state.modelSettings(first.id).contextLength))")
        }
        else { check(false, "the context field has the cursor") }
        if let panel { WindowTest.shot(panel, "loading-3-settings") }
        enter(.command)
        check(await loaded("Stub"), "Cmd-Return loads it")
        check(state.loadedModel?.contextLength == 6144, "with the context that was typed: \(state.loadedModel?.contextLength ?? 0)")
        state.updateModelSettings(first.id) { $0 = $0.withoutLoadChoices }

        WindowTest.press("l", [.command, .option], in: window)
        check(await SelfTest.wait(2) { state.picker == .settings(modelID: stubID, fromList: false) && panel != nil }, "Opt-Cmd-L opens the settings of the loaded model: \(String(describing: state.picker))")
        await pause(0.2)
        escape()
        _ = await SelfTest.wait(2) { panel == nil }

        state.settings.settingsBeforeOpening = true
        await openList()
        enter()
        check(await SelfTest.wait(2) { if case .settings = state.picker { return true } else { return false } }, "with the switch on, Return opens the settings")
        state.closePicker()
        await openList()
        enter(.option)
        check(await loaded("Other"), "and Option loads at once")
        await closeModel()
        state.choose(first, option: false)
        check(await SelfTest.wait(2) { state.picker == .settings(modelID: stubID, fromList: false) && panel != nil } && !state.isLoading, "an Open button shows the settings first")
        await pause(0.4)
        if let panel { WindowTest.shot(panel, "loading-3-before-opening") }
        escape()
        await pause(0.3)
        check(panel == nil && state.loadedModel == nil && !state.isLoading, "and closing them opens nothing")
        state.choose(first, option: false)
        _ = await SelfTest.wait(2) { panel != nil }
        await pause(0.2)
        enter(.command)
        check(await loaded("Stub"), "Open there opens it")
        state.choose(other, option: true)
        check(await loaded("Other"), "Option on an Open button opens it at once")
        state.settings.settingsBeforeOpening = false

        WindowTest.press("e", in: window)
        check(await SelfTest.wait(5) { state.loadedModel == nil }, "Cmd-E closes it, though the menu was last drawn for another state")
        await pause(0.2)
        WindowTest.shot(window, "loading-4-nothing-loaded")
        WindowTest.press("r", in: window)
        check(await loaded("Other"), "Cmd-E, then Cmd-R loads the last one again")
        await closeModel()
    }

    private static func waiting(_ first: LocalModel, _ other: LocalModel) async
    {
        way(other, "steady")
        state.selectedModelID = other.id

        state.newConversation()
        await send("One while it loads")
        check(state.isLoading && state.waiting.isWaiting, "Send with nothing loaded loads the last model")
        check(state.draft.text == "One while it loads" && asked("One while it loads") == 0, "the message stays in the box meanwhile")
        key("\r", 36, to: window)
        await pause(0.6)
        WindowTest.shot(window, "loading-5-waiting")
        let started = state.loadStarted
        await openMenu()
        state.pick(other)
        await pause(0.3)
        check(state.picker == nil && (state.loadStarted == started || state.loadedModel?.modelID == other.id), "picking the model that is opening closes the menu and does not begin again")
        check(await SelfTest.wait(15) { asked("One while it loads") > 0 }, "it was sent when the model was ready")
        await WindowTest.finishReply(state)
        check(asked("One while it loads") == 1 && state.draft.text.isEmpty, "once, though Return was pressed twice, and the box is empty")
        check(!WindowTest.lastReply(state).isEmpty, "and answered: \(WindowTest.lastReply(state))")
        check(state.settings.modelUse[other.id]?.seconds ?? 0 > 1.4, "the time the load took is kept: \(state.settings.modelUse[other.id]?.seconds ?? 0)")

        await closeModel()
        await send("Two, cancelled")
        check(state.expectedSeconds == nil || state.expectedSeconds! >= 2, "the expected time is shown only when it is worth it")
        await pause(0.4)
        let accepted = WindowTest.press("e", in: window)
        check(accepted, "Cmd-E is accepted while a model loads")
        await pause(2.5)
        check(asked("Two, cancelled") == 0 && state.draft.text == "Two, cancelled" && !state.waiting.isWaiting && state.loadedModel == nil, "Cancel stops the load and keeps the text: \(asked("Two, cancelled")) sent, \"\(state.draft.text)\", \(state.waiting.isWaiting ? "waiting" : "not waiting"), \(state.loadedModel == nil ? "not loaded" : "loaded")")

        await closeModel()
        await send("Three, taken back")
        state.settleWaiting(.stopped)
        _ = await loaded("Other")
        await pause(0.3)
        check(state.loadedModel != nil && asked("Three, taken back") == 0 && state.draft.text == "Three, taken back", "Don't send keeps the text and still loads")

        await closeModel()
        await send("Four")
        composer?.insertText(" and more", replacementRange: NSRange(location: 4, length: 0))
        await pause(0.1)
        check(!state.waiting.isWaiting, "changing the text takes it back")
        _ = await loaded("Other")
        await pause(0.3)
        check(asked("Four") == 0 && state.draft.text == "Four and more", "and nothing is sent by itself")

        await closeModel()
        state.newConversation()
        let chat = state.currentID
        await send("Five, sent from here")
        state.screen = .models
        await pause(0.2)
        state.currentID = state.conversations.first { $0.id != chat }?.id
        state.screen = .chat
        await pause(0.3)
        check(composer?.string == "Five, sent from here", "the text is still in the box after looking at another screen")
        WindowTest.shot(window, "loading-6-another-chat")
        _ = await SelfTest.wait(15) { asked("Five, sent from here") > 0 }
        check(state.conversations.first { $0.id == chat }?.messages.first?.content == "Five, sent from here", "it went to the chat it was written in")
        await WindowTest.finishReply(state)
        check(state.conversations.first { $0.id == chat }?.messages.count == 2 && asked("Five, sent from here") == 1, "and was answered there")

        await closeModel()
        way(other, "tiered")
        await send("Six, and the engine gives up")
        _ = await SelfTest.wait(15) { if case .failed = state.loadState { return true } else { return false } }
        await pause(0.3)
        check(state.lastFailure != nil && state.draft.text == "Six, and the engine gives up" && !state.waiting.isWaiting, "a load that fails keeps the text")
        WindowTest.shot(window, "loading-7-failed")
        way(other, nil)
        state.loadState = .unloaded

        state.draft.text = ""
        state.updateModelSettings(other.id) { ($0.gpuLayers, $0.cpuExpertLayers) = (99, 0) }
        await send("Seven, too big")
        check(await SelfTest.wait(5) { window.attachedSheet != nil }, "a load that will not fit asks first")
        check(state.waiting.isWaiting && asked("Seven, too big") == 0, "the message waits for the answer")
        state.declineLoad()
        _ = await SelfTest.wait(5) { window.attachedSheet == nil }
        check(state.draft.text == "Seven, too big" && !state.waiting.isWaiting, "Cancel keeps the text")
        state.submit()
        _ = await SelfTest.wait(5) { window.attachedSheet != nil }
        await pause(0.3)
        state.confirmLoad()
        _ = await SelfTest.wait(15) { asked("Seven, too big") > 0 }
        await WindowTest.finishReply(state)
        check(asked("Seven, too big") == 1 && state.draft.text.isEmpty, "Open anyway loads it and sends")

        //Saying no must leave the loaded model alone
        await state.load(first)
        check(state.loadedModel?.modelID == first.id, "another is loaded")
        state.begin(other)
        _ = await SelfTest.wait(5) { window.attachedSheet != nil }
        await pause(0.3)
        state.declineLoad()
        _ = await SelfTest.wait(5) { window.attachedSheet == nil }
        check(state.loadedModel?.modelID == first.id && state.selectedModelID == first.id, "Cancel leaves the loaded model loaded")
        await send("Eight, still there")
        await WindowTest.finishReply(state)
        check(asked("Eight, still there") == 1 && !WindowTest.lastReply(state).isEmpty, "and it answers: \(WindowTest.lastReply(state))")
        state.updateModelSettings(other.id) { $0 = $0.withoutLoadChoices }
        await short(first, other)

        //The second must win, with only one engine left running
        way(first, "steady")
        way(other, "steady")
        state.begin(first)
        await pause(0.5)
        state.begin(other)
        check(await loaded("Other"), "picking another while one loads switches to it")
        await pause(2)
        check(state.loadedModel?.modelID == other.id, "and the first does not come back")
        let record = ((try? String(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt"), encoding: .utf8)) ?? "").split(separator: "\n")
        let running = record.filter { $0.hasSuffix("started") }.count - record.filter { $0.hasSuffix("stopped") }.count
        print("      engines started and not stopped by their own account: \(running), one of which gave up as it loaded")
    }

    //It fits this Mac, but other apps have the memory
    private static func short(_ first: LocalModel, _ other: LocalModel) async
    {
        guard var estimate = state.estimate(for: other) else { return check(false, "there is a plan") }
        //The pretend model is small, so it is given a long chat and the bigger way of working
        state.updateModelSettings(other.id) { ($0.contextLength, $0.flashAttention) = (other.info?.contextLength, false) }
        estimate = state.estimate(for: other) ?? estimate
        check(estimate.verdict != .tooBig && estimate.ramBytes > MemoryShortage.MARGIN, "the plan fits and needs \(ByteText.string(estimate.ramBytes))")
        let key = other.id + " | test"
        state.pastRuns.files[key] = [PastRun(estimate, failure: .memory)]
        state.freeMemory = { FreeMemory.Reading(free: 0, wired: 0) }
        state.begin(other)
        check(await SelfTest.wait(5) { window.attachedSheet != nil }, "a model that other apps leave no memory for asks first")
        await pause(0.4)
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "loading-10-short") }
        guard case .needsConfirmation(_, _, let question?) = state.loadState else { return check(false, "the question is about free memory: \(state.loadState)") }
        print("      " + question.words(name: state.name(of: other)))
        check(question.closing == state.name(of: first), "it names the model that would close")
        state.declineLoad()
        _ = await SelfTest.wait(5) { window.attachedSheet == nil }
        check(state.loadedModel?.modelID == first.id, "Cancel leaves the loaded model loaded")

        await closeModel()
        state.selectedModelID = other.id
        await send("Nine, little memory")
        check(await SelfTest.wait(5) { window.attachedSheet != nil } && state.waiting.isWaiting, "a message waits for the answer")
        await pause(0.3)
        state.confirmLoad()
        check(await SelfTest.wait(15) { asked("Nine, little memory") > 0 }, "Open anyway opens it without asking again, and sends")
        await WindowTest.finishReply(state)
        check(state.loadedModel?.modelID == other.id && asked("Nine, little memory") == 1, "once")
        check(state.pastRuns.files[key]?.count == 1, "and what failed before is still known")
        state.pastRuns.files[key] = nil
        state.ignoreOtherApps()
        state.updateModelSettings(other.id) { $0 = $0.withoutLoadChoices }
    }

    private static func pictures(_ first: LocalModel, _ other: LocalModel) async
    {
        state.selectedModelID = first.id
        way(first, "steady")
        check(state.pictureRefusal == nil, "a picture can be added before the model is loaded: \(state.pictureRefusal ?? "")")
        let image = NSImage(size: NSSize(width: 64, height: 48), flipped: false) { NSColor.systemTeal.setFill(); $0.fill(); return true }
        guard let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return check(false, "a picture was drawn") }
        let file = AppInfo.dataFolder.appendingPathComponent("sample.png")
        try? png.write(to: file)
        state.attach([.file(file)])
        _ = await SelfTest.wait(5) { state.attached.count == 1 && state.preparingPictures == 0 }
        await send("What is this?")
        check(state.waiting.message?.pictures.count == 1, "it waits with its picture")
        WindowTest.shot(window, "loading-8-picture")
        _ = await SelfTest.wait(15) { asked("What is this?") > 0 }
        check(state.attached.isEmpty && state.current?.messages.first?.pictures?.count == 1, "sent with the picture, and the box is empty")
        await WindowTest.finishReply(state)
        print("      " + WindowTest.lastReply(state))

        await closeModel()
        state.attach([.file(file)])
        _ = await SelfTest.wait(5) { state.attached.count == 1 && state.preparingPictures == 0 }
        await send("And this?")
        state.begin(other)
        _ = await loaded("Other")
        await pause(0.4)
        check(asked("And this?") == 0 && state.draft.text == "And this?" && state.attached.count == 1, "a model that cannot see is not sent the picture, and nothing is lost")
        WindowTest.shot(window, "loading-9-blind")
        state.attached = []
    }
}

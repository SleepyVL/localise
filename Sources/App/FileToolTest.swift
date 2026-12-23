import AppKit

//Run with: LOCALISE_HOME=<folder> Localise --self-test window filetool (pretend engine) or filetool (real model)

@MainActor
enum FileToolTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    //Beside the data folder, because the tool cannot reach inside it
    private static func makeFolder() -> String
    {
        let folder = AppInfo.dataFolder.deletingLastPathComponent().appendingPathComponent("file-tool-" + UUID().uuidString.prefix(6))
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return FilePlace.real(folder.path) ?? folder.path
    }

    private static func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    private static func press(_ key: String, code: UInt16, in sheet: NSWindow)
    {
        if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                                        context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) { sheet.sendEvent(event) }
    }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        let before = state.toolSettings
        let folder = makeFolder()
        defer { state.toolSettings = before; try? FileManager.default.removeItem(atPath: folder) }
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "there is a model") }
        await state.load(model)
        guard state.loadedModel != nil else { return check(false, "the model loaded") }
        check(state.activeTools.isEmpty, "with the tool off, nothing about files is sent")
        state.toolSettings.files = FileSettings(on: true, folders: [folder])
        check(state.activeTools.map(\.name) == FileTools.NAMES, "switched on, its tools are sent")
        let skills = state.settings.enabledSkills
        state.settings.enabledSkills = state.skills.prefix(1).map(\.id)
        check(state.toolsOn == FileTools.NAMES.count, "the tools for reading a skill are not counted: \(state.toolsOn) of \(state.activeTools.count)")
        state.settings.enabledSkills = skills

        //Makes one call, answers its sheet with a key and returns what the model was told
        func call(_ tool: String, _ arguments: [String: String], key: (String, UInt16)?, shot name: String? = nil) async -> String
        {
            state.newConversation()
            state.screen = .chat
            await WindowTest.pause(0.2)
            window.makeFirstResponder(WindowTest.firstTextView(in: window.contentView))
            let json = JSONValue.object(arguments.mapValues { .string($0) }).text()
            state.send("Use \(tool) \(json)")
            if let key
            {
                let up = await SelfTest.wait(8) { state.pendingApproval != nil && window.attachedSheet != nil }
                check(up, "\(tool) puts the question on screen")
                await WindowTest.pause(0.8)
                if let sheet = window.attachedSheet
                {
                    if let name { WindowTest.shot(sheet, name) }
                    press(key.0, code: key.1, in: sheet)
                }
                let answered = await SelfTest.wait(4) { state.pendingApproval == nil }
                check(answered, "the key answered it")
                if !answered { state.resolveApproval(.deny) }
            }
            else
            {
                let asked = await SelfTest.wait(2) { state.pendingApproval != nil }
                check(!asked, "\(tool) runs without a question")
                if asked { state.resolveApproval(.deny) }
            }
            await WindowTest.finishReply(state, seconds: 20)
            return state.current?.messages.last { $0.role == .tool }?.content ?? ""
        }
        let (yes, no) = (("\r", UInt16(36)), ("\u{1B}", UInt16(53)))
        let page = "<!DOCTYPE html>\n<html><head><title>A saved page</title></head>\n<body>\n" + (1...60).map { "<p>Line \($0) &lt; the next</p>" }.joined(separator: "\n") + "\n</body></html>\n"
        let file = folder + "/Pages/localise test page.html"

        var told = await call("write_file", ["path": file, "content": page], key: no, shot: "filetool-1-new")
        check(!FileManager.default.fileExists(atPath: folder + "/Pages"), "Escape saved nothing")
        check(told.contains("did not allow"), "and the model was told so")
        told = await call("write_file", ["path": file, "content": page], key: yes)
        check(text(file) == page, "Return saved the file exactly, in a new folder")
        check(told.contains("Saved"), "and the model was told: \(told)")
        await WindowTest.pause(0.4)
        WindowTest.shot(window, "filetool-2-saved")
        told = await call("read_file", ["path": file], key: nil)
        check(told.contains("Line 60 &lt; the next"), "the file can be read back")
        told = await call("edit_file", ["path": file, "old_text": "<p>Line 7 &lt; the next</p>", "new_text": "<p>Line seven</p>"], key: yes, shot: "filetool-3-change")
        check(text(file)?.contains("<p>Line seven</p>") == true, "a change is made")
        told = await call("write_file", ["path": file, "content": "new\n"], key: yes, shot: "filetool-4-replace")
        check(text(file) == "new\n" && told.contains("Trash"), "a file is replaced, and the old one goes to the Trash: \(told)")
        told = await call("write_file", ["path": folder + "/.hidden", "content": "x"], key: no, shot: "filetool-5-hidden")
        told = await call("read_file", ["path": NSHomeDirectory() + "/.zshrc"], key: nil)
        check(told.contains("outside the folders"), "a file outside the folder is refused: \(told.prefix(60))")
        told = await call("read_file", ["path": AppInfo.mcpFile.path], key: nil)
        check(told.contains("outside the folders") || told.contains("own folder"), "and so is Localise's own folder")
        state.toolSettings.files.saveWithoutAsking = true
        told = await call("write_file", ["path": folder + "/easy.txt", "content": "x"], key: nil)
        check(text(folder + "/easy.txt") == "x", "with the question switched off, it is saved")
        state.toolSettings.files.saveWithoutAsking = false
        state.screen = .tools
        let look = (NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        for (name, word) in [(NSAppearance.Name.darkAqua, "dark"), (.aqua, "light")]
        {
            NSApp.appearance = NSAppearance(named: name)
            await WindowTest.pause(0.5)
            WindowTest.shot(window, "filetool-6-tools-\(word)")
        }
        (NSApp.appearance, state.settings.forceDark) = look
        state.unload()
    }

    static func real(_ state: AppState) async
    {
        let before = (state.toolSettings, state.settings.enabledSkills)
        let folder = makeFolder()
        defer { (state.toolSettings, state.settings.enabledSkills) = before; try? FileManager.default.removeItem(atPath: folder) }
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "a model is in the models folder") }
        await state.load(model)
        guard let loaded = state.loadedModel else { return check(false, "the model loaded: \(state.loadState)") }
        check(true, "loaded \(loaded.displayName) with \(loaded.contextLength) tokens")
        state.settings.enabledSkills = []
        state.toolSettings.files = FileSettings(on: true, folders: [folder])

        state.newConversation()
        let name = (folder as NSString).lastPathComponent
        var reply = await SelfTest.ask(state, "Make a small web page about hedgehogs, with a button that changes the background colour. Put it in a folder called Hedgehogs inside \(name).").reply
        SelfTest.describe(reply)
        let pages = (FileManager.default.enumerator(atPath: folder)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".html") }
        check(pages.count == 1 && pages[0].hasPrefix("Hedgehogs/"), "the model saved a page in a new folder by itself: \(pages)")
        guard let page = pages.first.map({ folder + "/" + $0 }), let saved = text(page) else { return }
        check(saved.lowercased().contains("<html") && !saved.contains("&lt;html") && !saved.contains("```"), "it is a real page (\(FileTools.lines(saved)))")
        try? FileManager.default.copyItem(atPath: page, toPath: AppInfo.dataFolder.appendingPathComponent("hedgehogs-\(UUID().uuidString.prefix(4)).html").path)

        reply = await SelfTest.ask(state, "Change the page's title to: Spiky Friends. Leave the rest as it is.").reply
        SelfTest.describe(reply)
        let changed = text(page) ?? ""
        check(changed.range(of: "<title>\\s*Spiky Friends\\s*</title>", options: .regularExpression) != nil, "it changed the title in the file")
        check(abs(changed.count - saved.count) < 200, "and left the rest alone (\(saved.count) and \(changed.count) characters)")

        try? "The boiler was last serviced on 14 March by Priya.\n".write(toFile: folder + "/house notes.txt", atomically: true, encoding: .utf8)
        state.newConversation()
        reply = await SelfTest.ask(state, "Look in \(name). Is there a note about the house, and who serviced the boiler?").reply
        SelfTest.describe(reply)
        check(reply.last?.content.contains("Priya") == true, "it found a note and read it")
        state.unload()
    }
}

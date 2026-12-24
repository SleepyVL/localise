import SwiftUI
import AppKit

//Run with: LOCALISE_HOME=<scratch folder> Localise --self-test window [test name]
//Shortcuts go to the menu bar and typing goes to the cursor. It cannot click
//Set LOCALISE_WINDOW_SHOTS to a folder to save pictures along the way

@MainActor
enum WindowTest
{
    static var requested: [String]?

    static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    static func pause(_ seconds: Double) async
    {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    static func menuItems(_ menu: NSMenu? = nil, under path: String = "") -> [(path: String, item: NSMenuItem)]
    {
        var found: [(String, NSMenuItem)] = []
        for item in (menu ?? NSApp.mainMenu)?.items ?? [] where !item.isSeparatorItem
        {
            let here = path.isEmpty ? item.title : path + " > " + item.title
            if let submenu = item.submenu { found += menuItems(submenu, under: here) }
            else { found.append((here, item)) }
        }
        return found
    }

    //Menus are only filled in as they open, so ask each one now
    static func refreshMenus(_ menu: NSMenu? = nil)
    {
        guard let menu = menu ?? NSApp.mainMenu else { return }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
        for item in menu.items
        {
            if let submenu = item.submenu { refreshMenus(submenu) }
        }
    }

    static func item(_ title: String) -> NSMenuItem?
    {
        menuItems().first { $0.item.title == title }?.item
    }

    static func expectItem(_ title: String, key: String, _ modifiers: NSEvent.ModifierFlags = .command)
    {
        guard let found = item(title) else
        {
            check(false, "menu item \"\(title)\" exists")
            return
        }
        let wanted: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        let matches = found.keyEquivalent == key && found.keyEquivalentModifierMask.intersection(wanted) == modifiers
        check(matches, "menu item \"\(title)\" has its shortcut (found \"\(found.keyEquivalent)\")")
    }

    @discardableResult
    static func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command, in window: NSWindow) -> Bool
    {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)
        else { return false }
        NSApp.mainMenu?.update()
        return NSApp.mainMenu?.performKeyEquivalent(with: event) ?? false
    }

    //Empty if no field has the cursor
    static func focusedPrompt(_ window: NSWindow) -> String
    {
        guard let editor = window.firstResponder as? NSTextView else { return "" }
        if let field = editor.delegate as? NSTextField { return field.placeholderString ?? field.placeholderAttributedString?.string ?? "" }
        return ""
    }

    static func shot(_ window: NSWindow, _ name: String)
    {
        guard let folder = ProcessInfo.processInfo.environment["LOCALISE_WINDOW_SHOTS"], !folder.isEmpty,
              let view = window.contentView?.superview ?? window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    static func run(state: AppState, arguments: [String]) async -> Int32
    {
        if (ProcessInfo.processInfo.environment["LOCALISE_HOME"] ?? "").isEmpty
        {
            print("Set LOCALISE_HOME to a scratch folder first. The window self-test changes settings and adds chats.")
            return 2
        }
        let remembered = WindowKeeper.shared.memory.frame
        state.ignoreOtherApps() //So that it goes the same way on a busy Mac
        _ = await SelfTest.wait(5) { NSApp.windows.contains { $0.isVisible && $0.canBecomeMain } }
        guard let window = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) else
        {
            check(false, "a window opened")
            return 1
        }
        check(true, "a window opened: \(Int(window.frame.width)) by \(Int(window.frame.height)) at \(Int(window.frame.minX)), \(Int(window.frame.minY))")
        await pause(0.5)
        WindowKeeper.shared.drawsUnseen = !arguments.contains("speed")
        //SwiftUI only lists the page for VoiceOver, so ask as it would. Not in the speed test
        if !arguments.contains("speed") { NSApp.perform(Selector(("accessibilitySetValue:forAttribute:")), with: true as NSNumber, with: "AXEnhancedUserInterface") }

        if arguments.contains("replies")
        {
            await checkReplies(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("controls")
        {
            await ReplyControlsTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("filetool")
        {
            await FileToolTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("documents")
        {
            await DocumentTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("loading")
        {
            await PickerTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("updates")
        {
            await UpdateTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("presets")
        {
            await PresetTest.run(window, state)
            print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
            return SelfTest.failures == 0 ? 0 : 1
        }
        if arguments.contains("speed")
        {
            await measureSpeed(window, state, tokens: arguments.compactMap { Int($0) }.first ?? 250, brief: arguments.contains("brief"))
            return SelfTest.failures == 0 ? 0 : 1
        }
        checkWindow(window, remembered: remembered)
        await checkMenus(window, state)
        await checkLooks(window, state)
        await checkSettings(state)
        await checkChatPage(window, state)
        await checkMemory(window)
        if arguments.contains("fullscreen") { await checkFullScreen(window) }
        if arguments.contains("model") { await checkModel(window, state) }

        print(SelfTest.failures == 0 ? "\nWindow self-test passed" : "\nWindow self-test FAILED (\(SelfTest.failures))")
        return SelfTest.failures == 0 ? 0 : 1
    }

    //Seconds used by this app and by WindowServer
    private static func processorTime() -> (app: Double, drawing: Double)
    {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        let ps = Process()
        let pipe = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/sh")
        ps.arguments = ["-c", "ps -o time= -p $(pgrep -x WindowServer)"]
        ps.standardOutput = pipe
        try? ps.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        let drawing = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").reduce(0.0) { $0 * 60 + (Double($1) ?? 0) }
        return (seconds(usage.ru_utime) + seconds(usage.ru_stime), drawing)
    }

    //Same prompt, seed and length each time, in turns because the engine speeds up as it goes
    //Compare the time per round, as drafting changes how many tokens are in one
    static func measureSpeed(_ window: NSWindow, _ state: AppState, tokens: Int, brief: Bool) async
    {
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "a model is in the models folder") }
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown }
        state.screen = .chat
        await state.load(model)
        guard state.loadedModel != nil, let process = state.process else { return check(false, "model loaded: \(state.loadState)") }
        let ready = Date()
        _ = await SelfTest.wait(60) { !state.warmingUp }
        print(String(format: "      loaded %@, warmed up in %.1f s", state.loadedModel?.estimate.layoutName ?? "", Date().timeIntervalSince(ready)))

        let prompt = brief ? "Write about 300 words on why the Romans built straight roads."
            : "Explain to a curious teenager how a vaccine trains the immune system, in about 450 words, in plain English, with one everyday analogy."
        let fixed: [String: JSONValue] = ["temperature": .number(0), "top_k": .number(1), "seed": .number(42), "max_tokens": .number(Double(tokens))]
        let ownSampling: [String: JSONValue] = ["seed": .number(42), "max_tokens": .number(Double(tokens))]
        let plain: [String: JSONValue] = ["temperature": .number(1), "top_k": .number(20), "top_p": .number(0.95), "min_p": .number(0), "seed": .number(42),
                                          "max_tokens": .number(Double(tokens)), "chat_template_kwargs": .object(["enable_thinking": .bool(false)])]
        func line(_ name: String, _ t: ServerTimings, wall: Double, before: (app: Double, drawing: Double), updates: Int)
        {
            let after = processorTime()
            let rounds = max(t.predictedTokens - t.draftAccepted, 1)
            print(String(format: "SPEED %@: \(WindowKeeper.shared.isSeen ? "seen" : "unseen"), prompt %d (%d kept) in %.0f ms, %d tokens, %.2f tokens/s, %d rounds, %.2f tokens a round, %.1f ms a round, app %.1f%% drawing %.1f%% of a core, %d updates",
                         name.padding(toLength: 20, withPad: " ", startingAt: 0), t.promptTokens, t.cachedTokens, t.promptMS, t.predictedTokens,
                         1000 * Double(t.predictedTokens) / max(t.predictedMS, 1), rounds, Double(t.predictedTokens) / Double(rounds), t.predictedMS / Double(rounds),
                         100 * (after.app - before.app) / wall, 100 * (after.drawing - before.drawing) / wall, updates))
            fflush(stdout)
        }
        let turns = brief ? ["first", "idle", "shown", "hidden", "shown", "idle"]
            : ["own", "own, engine alone", "plain", "plain, engine alone", "steady", "own, hidden"]
        for turn in turns
        {
            let alone = turn.hasSuffix("engine alone")
            if turn.hasSuffix("hidden") || alone { window.orderOut(nil) } else { window.orderFrontRegardless() }
            if turn == "idle"
            {
                await pause(1)
                let before = processorTime()
                await pause(8)
                let after = processorTime()
                print(String(format: "SPEED idle            : app %.1f%% drawing %.1f%% of a core", 100 * (after.app - before.app) / 8, 100 * (after.drawing - before.drawing) / 8))
                continue
            }
            state.newConversation()
            state.testExtra = turn.hasPrefix("own") ? ownSampling : turn.hasPrefix("plain") ? plain : fixed
            await pause(1)
            let before = processorTime()
            let started = Date()
            if alone
            {
                //The same request with nothing drawn until it is done
                var request = URLRequest(url: process.baseURL.appendingPathComponent("v1/chat/completions"))
                request.httpMethod = "POST"
                request.timeoutInterval = 300
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                let body = ChatRequest.body(systemPrompt: AppSettings.composeSystemPrompt(userPrompt: state.userSystemPrompt, skills: state.enabledSkills),
                                            history: [ChatMessage(role: .user, content: prompt)], tools: state.activeTools, sampling: state.chosenSampling, extra: state.requestExtra)
                var json = JSONValue.parse(body)?.objectValue ?? [:]
                json["stream"] = .bool(false)
                json["timings_per_token"] = nil
                request.httpBody = JSONValue.object(json).data()
                guard let (data, _) = try? await URLSession.shared.data(for: request), let timings = ServerTimings.decode(JSONValue.parse(data)?["timings"])
                else { check(false, "the engine answered"); continue }
                line(turn, timings, wall: Date().timeIntervalSince(started), before: before, updates: 0)
                continue
            }
            let answer = await SelfTest.ask(state, prompt)
            guard let stats = answer.reply.last?.stats else { check(false, "a reply came"); continue }
            var timings = ServerTimings()
            timings.cachedTokens = stats.cachedTokens ?? 0
            timings.promptTokens = stats.promptTokens
            timings.promptMS = stats.timeToFirstTokenMS
            timings.predictedTokens = stats.predictedTokens
            timings.predictedMS = 1000 * Double(stats.predictedTokens) / max(stats.tokensPerSecond, 0.01)
            timings.draftAccepted = stats.draftAccepted ?? 0
            line(turn, timings, wall: Date().timeIntervalSince(started), before: before, updates: answer.updates)
        }
        window.orderFrontRegardless()
    }

    static func checkWindow(_ window: NSWindow, remembered: CGRect?)
    {
        let minimum = CGSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
        if let remembered, let fitted = WindowMemory.fitted(remembered, screens: NSScreen.screens.map(\.visibleFrame), minimum: minimum)
        {
            check(window.frame == fitted, "the window came back where window.json said (\(fitted))")
        }
        else
        {
            print("      no remembered place for this data folder, so the window opened at its default")
        }
        check(window.minSize.width >= minimum.width && window.minSize.height >= minimum.height,
              "the window cannot be dragged smaller than \(Int(minimum.width)) by \(Int(minimum.height)) (limit is \(Int(window.minSize.width)) by \(Int(window.minSize.height)))")
        let barHeight = window.frame.height - window.contentLayoutRect.height
        if let close = window.standardWindowButton(.closeButton), let holder = close.superview
        {
            let inWindow = holder.convert(close.frame, to: nil)
            let fromTop = window.frame.height - inWindow.midY
            print("      title bar is \(barHeight) high; the close button's middle is \(fromTop) from the top and \(inWindow.minX) from the left")
            //macOS has no title bar of this exact height
            check(barHeight >= Theme.BAR_HEIGHT && barHeight - Theme.BAR_HEIGHT <= 4, "the title bar is about as tall as the app's top bar (\(Int(Theme.BAR_HEIGHT)))")
            check(abs(fromTop - Theme.BAR_HEIGHT / 2) <= 1.5, "the close, minimise and zoom buttons are centred in the top bar")
        }
        check(window.styleMask.contains(.resizable) && window.styleMask.contains(.closable) && window.styleMask.contains(.miniaturizable),
              "the window can be resized, closed and minimised")
        check(window.collectionBehavior.contains(.fullScreenPrimary) || window.styleMask.contains(.resizable), "the window can go full screen")
        check(!NSWindow.allowsAutomaticWindowTabbing, "window tabs are off")
        check(NSApp.windows.filter { $0.canBecomeMain }.count == 1, "there is exactly one main window")
        shot(window, "window-start")
    }

    static func checkMenus(_ window: NSWindow, _ state: AppState) async
    {
        let titles = NSApp.mainMenu?.items.map(\.title) ?? []
        print("      menu bar: \(titles.joined(separator: ", "))")
        for wanted in ["File", "Edit", "View", "Model", "Window", "Help"]
        {
            check(titles.contains(wanted), "the menu bar has \(wanted)")
        }
        expectItem("Settings…", key: ",")
        expectItem("New Chat", key: "n")
        expectItem("Find", key: "f")
        expectItem("Close", key: "w")
        expectItem("Quit \(AppInfo.name)", key: "q")
        expectItem("Minimize", key: "m")
        state.screen = .chat
        refreshMenus()
        expectItem(state.sidebarVisible ? "Hide Sidebar" : "Show Sidebar", key: "s", [.command, .control])
        expectItem(state.inspectorVisible ? "Hide Chat Settings" : "Show Chat Settings", key: "i", [.command, .option])
        expectItem("Choose Model…", key: "l")
        expectItem("Model Settings…", key: "l", [.command, .option])
        expectItem(state.modelToLoad.map { "Open \(state.name(of: $0))" } ?? "Open Model", key: "r")
        expectItem("Close Model", key: "e")
        expectItem("Stop Generating", key: ".")
        refreshMenus()
        print("      View menu: \(menuItems().filter { $0.path.hasPrefix("View") }.map(\.item.title).joined(separator: ", "))")
        //macOS adds this item itself, and only once the app is in front
        let fullScreen = menuItems().first { $0.item.action == #selector(NSWindow.toggleFullScreen(_:)) || $0.item.title.contains("Full Screen") }
        if let fullScreen { check(true, "the View menu has \"\(fullScreen.item.title)\"") }
        else { print("SKIP  full screen menu item: not in the menu (active: \(NSApp.isActive), key window: \(window.isKeyWindow))") }
        check(!menuItems().contains { $0.item.title.contains("Tab Bar") || $0.item.title == "New Window" }, "no tab or new-window commands are offered")
        check(item("Show Data Folder") != nil && item("Show Crash Reports") != nil, "Help offers the data folder and the crash reports")

        for (index, screen) in Screen.allCases.filter({ $0 != .settings }).enumerated()
        {
            expectItem(screen.rawValue, key: "\(index + 1)")
            state.screen = index == 0 ? .settings : .chat
            let handled = press("\(index + 1)", in: window)
            await pause(0.15)
            check(handled && state.screen == screen, "Cmd-\(index + 1) shows \(screen.rawValue)")
            shot(window, "screen-\(index + 1)")
        }

        state.screen = .discover
        press(",", in: window)
        check(state.screen == .settings, "Cmd-, shows Settings")

        press("n", in: window)
        await pause(0.2)
        check(state.screen == .chat && state.current?.messages.isEmpty == true, "Cmd-N goes to Chat with an empty chat open")

        //Skills only has a search once there are enough of them
        var searchable = [(Screen.chat, "Search chats"), (.discover, "Search every model on Hugging Face")]
        if state.skills.count > 8 { searchable.append((.skills, "Search \(state.skills.count) skills")) }
        for (screen, prompt) in searchable
        {
            state.screen = screen
            await pause(0.4)
            _ = window.makeFirstResponder(nil)
            let handled = press("f", in: window)
            await pause(0.2)
            check(handled && focusedPrompt(window).hasPrefix(prompt), "Cmd-F on \(screen.rawValue) puts the cursor in its search box (found \"\(focusedPrompt(window))\")")
        }
        state.screen = .developer
        await pause(0.4)
        check(!WindowKeeper.shared.focusSearch(), "Find has nothing to focus on Developer, which has no search box")

        await checkSidebar(window, state)
        await checkChatKeys(window, state)
        await checkBar(window, state)
        checkDownloads(state)
        checkThinkingTime()
        await checkPanels(window, state)

        refreshMenus()
        check(item("Close Model")?.isEnabled == false, "Close Model is greyed out with nothing loaded")
        check(item("Stop Generating")?.isEnabled == false, "Stop Generating is greyed out when nothing is being written")
    }

    static func checkSidebar(_ window: NSWindow, _ state: AppState) async
    {
        if !state.sidebarVisible { state.togglePanel(.sidebar) }
        for screen in Screen.allCases
        {
            state.screen = screen
            await pause(0.2)
            press("s", [.command, .control], in: window)
            await pause(0.2)
            let hidden = !state.sidebarVisible
            if screen == .models { shot(window, "sidebar-hidden-my-models") }
            press("s", [.command, .control], in: window)
            await pause(0.2)
            check(hidden && state.sidebarVisible, "Ctrl-Cmd-S hides the sidebar and shows it again on \(screen.rawValue)")
        }

        state.screen = .chat
        state.togglePanel(.sidebar)
        state.searchingChats = false
        await pause(0.2)
        press("f", in: window)
        await pause(0.4)
        check(state.sidebarVisible && state.searchingChats && focusedPrompt(window) == ChatList.SEARCH_PROMPT, "Cmd-F with the sidebar away brings it back and searches the chats")
        shot(window, "sidebar-search")

        state.screen = .discover
        await pause(0.4)
        press("f", in: window)
        await pause(0.2)
        check(focusedPrompt(window).hasPrefix("Search"), "Cmd-F on Find models searches for models (found \"\(focusedPrompt(window))\")")
        check(focusedPrompt(window) != ChatList.SEARCH_PROMPT, "and not the chats")
        state.searchingChats = false
        state.screen = .chat
        await pause(0.2)
    }

    static func checkChatKeys(_ window: NSWindow, _ state: AppState) async
    {
        func key(_ characters: String, _ code: UInt16)
        {
            for type in [NSEvent.EventType.keyDown, .keyUp]
            {
                NSEvent.keyEvent(with: type, location: .zero, modifierFlags: code == 51 ? [] : [.function, .numericPad], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                 context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code).map(window.sendEvent)
            }
        }
        for title in ["Keys one", "Keys two", "Keys three"]
        {
            state.newConversation()
            state.updateCurrent
            {
                $0.title = title
                $0.messages = [ChatMessage(role: .user, content: title)]
            }
        }
        state.screen = .chat
        await pause(0.4)
        let count = state.conversations.count
        check(pressRow("Keys two", in: window), "a chat in the list can be pressed")
        await pause(0.4)
        check(state.current?.title == "Keys two", "and is shown")
        guard let list = focusList(window) else { return check(false, "the list of chats can take the keyboard") }
        state.screen = .tools
        await pause(0.4)
        _ = window.makeFirstResponder(list)
        await pause(0.1)
        key("\u{7F}", 51)
        await pause(0.4)
        check(window.attachedSheet == nil && state.conversations.count == count, "Delete on another screen asks about no chat, for none is lit")

        //Opens the chat page, but the list keeps the keys
        key("\u{F701}", 125)
        await pause(0.5)
        let first = state.currentID
        check(state.screen == .chat && !(window.firstResponder is NSTextView), "an arrow key from there opens a chat, and the message box does not take the keyboard")
        key("\u{F701}", 125)
        await pause(0.4)
        check(state.currentID != first && state.draft.text.isEmpty, "so the next arrow key goes on to the next chat")
        key("\u{7F}", 51)
        await pause(0.5)
        let title = state.current?.title ?? ""
        check(window.attachedSheet.map { says(title, in: $0) } == true, "Delete on the chat page asks by name: \(title)")
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        await pause(0.4)

        let hidden = state.currentID
        state.findChats()
        await pause(0.5)
        let other = title == "Keys one" ? "three" : "one"
        check(focusedPrompt(window) == ChatList.SEARCH_PROMPT, "the search over the chats has the cursor")
        (window.firstResponder as? NSTextView)?.insertText(other, replacementRange: NSRange(location: NSNotFound, length: 0))
        await pause(0.4)
        shot(window, "sidebar-search-hides-open")
        check(window.makeFirstResponder(list) && window.firstResponder === list, "the found chats can take the keyboard")
        key("\u{7F}", 51)
        await pause(0.4)
        check(state.currentID == hidden && window.attachedSheet == nil, "Delete leaves an open chat alone that the search has hidden")
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        await pause(0.3)
        key("\u{F701}", 125)
        await pause(0.4)
        check(state.current?.title == "Keys " + other, "and the same keys do reach the list: Down opens the one found (\(state.current?.title ?? "none"))")
        state.searchingChats = false
        await pause(0.3)
        for chat in state.conversations where chat.title.hasPrefix("Keys ") { state.deleteConversation(chat.id) }
        await pause(0.2)
    }

    private static func focusList(_ window: NSWindow) -> NSResponder?
    {
        _ = window.makeFirstResponder(nil)
        for _ in 0..<40
        {
            window.selectNextKeyView(nil)
            if let view = window.firstResponder as? NSView, !(view is NSTextView), view.convert(view.bounds, to: nil).maxX <= Theme.SIDEBAR_WIDTH + 1, view.bounds.height > 100 { return view }
        }
        return nil
    }

    static func checkBar(_ window: NSWindow, _ state: AppState) async
    {
        func middle() -> CGFloat?
        {
            guard let bar = parts(of: window).first(where: { part in words(of: part).contains("Model") && part.responds(to: #selector(NSView.accessibilityPerformPress)) }),
                  let frame = (bar as AnyObject).accessibilityFrame?() else { return nil }
            return frame.midX - window.frame.minX
        }
        let before = (state.selectedModelID, state.loadState, state.screen)
        var places: [(String, CGFloat)] = []
        for (name, load, chosen) in [("nothing open", LoadState.unloaded, nil), ("one chosen", .unloaded, state.models.first?.id),
                                     ("opening", .loading(modelID: state.models.first?.id ?? "", progress: 0.4), state.models.first?.id), ("failed", .failed("It stopped."), state.models.first?.id)] as [(String, LoadState, String?)]
        {
            (state.selectedModelID, state.loadState) = (chosen, load)
            for screen in [Screen.chat, .discover, .settings]
            {
                state.screen = screen
                await pause(0.25)
                if let place = middle() { places.append(("\(name), \(screen.rawValue)", place)) } else { check(false, "the model bar is found: \(name), \(screen.rawValue)") }
            }
            shot(window, "bar-" + name.replacingOccurrences(of: " ", with: "-"))
        }
        (state.selectedModelID, state.loadState, state.screen) = before
        let centre = Theme.SIDEBAR_WIDTH + (window.frame.width - Theme.SIDEBAR_WIDTH) / 2
        let off = places.filter { abs($0.1 - centre) > 1 }
        check(off.isEmpty && places.count == 12, "the model bar stays in the middle, at \(Int(centre)): \(off.map { "\($0.0) is at \(Int($0.1))" }.joined(separator: ", "))")
        await pause(0.2)
    }

    //Stopping or failing must redraw the sidebar, data arriving must not
    static func checkDownloads(_ state: AppState)
    {
        let before = state.downloads
        let item = DownloadItem(refused: "No room", repo: "a/b", fileID: "c.gguf", name: "Atlas")
        state.downloads = [item]
        var changes = 0
        let watching = state.objectWillChange.sink { changes += 1 }
        item.state = .downloading
        item.receivedBytes = 10
        item.receivedBytes = 20
        item.state = .downloading
        item.state = .paused
        item.state = .failed("No room")
        check(changes == 3, "the app hears of a download that begins, pauses and fails, and of nothing else: \(changes)")
        watching.cancel()
        state.downloads = before
    }

    //Must be right even when the window is hidden
    static func checkThinkingTime()
    {
        let live = LiveReply()
        live.isSeen = { false }
        live.begin(ChatMessage(role: .assistant, content: ""), in: UUID())
        Thread.sleep(forTimeInterval: 0.6)
        live.append(content: "", reasoning: "Hm")
        check(live.thoughtSeconds == nil, "while it thinks there is no time yet")
        Thread.sleep(forTimeInterval: 1.1)
        live.append(content: "Yes", reasoning: "")
        Thread.sleep(forTimeInterval: 0.6)
        live.append(content: ".", reasoning: "")
        check(live.thoughtSeconds == 1, "the time is from the first thought to the first word: \(live.thoughtSeconds ?? -1) s")
        live.reset()
        live.begin(ChatMessage(role: .assistant, content: ""), in: UUID())
        live.append(content: "Yes", reasoning: "")
        check(live.thoughtSeconds == nil, "a reply without thoughts has none")
        live.reset()

        for tool in [true, false]
        {
            let reply = ChatMessage(role: .assistant, content: "")
            live.begin(reply, in: UUID())
            live.append(content: "", reasoning: "Hm")
            Thread.sleep(forTimeInterval: 0.7)
            if tool { live.setToolCalls([]) }
            if tool { Thread.sleep(forTimeInterval: 1) }
            check(live.thoughtSeconds(of: reply) == 1, "thinking that ends in \(tool ? "a tool call" : "a stop") has its time: \(live.thoughtSeconds ?? -1) s")
            check(live.thoughtSeconds(of: ChatMessage(role: .assistant, content: "")) == nil, "and a note about too many tool rounds does not take it")
            live.end()
            check(live.thoughtSeconds == nil, "nor is it left over when the reply has ended")
            live.reset()
        }
    }

    static func checkPanels(_ window: NSWindow, _ state: AppState) async
    {
        guard let screen = window.screen?.visibleFrame else { return }
        let before = window.frame
        let wide = NSRect(x: screen.minX + 20, y: screen.minY + 20, width: min(screen.width - 40, 1280), height: 700)
        guard wide.width >= PanelLayout.WIDE_FROM else
        {
            print("SKIP  side panels: this screen is too narrow for a wide window")
            return
        }
        state.screen = .chat
        window.setFrame(wide, display: true)
        await pause(0.4)
        check(!state.narrowWindow, "a window \(Int(wide.width)) wide counts as wide")
        if !state.showChatList { state.togglePanel(.sidebar) }
        if !state.settings.showInspector { state.togglePanel(.inspector) }
        check(state.sidebarVisible && state.inspectorVisible, "a wide window shows the sidebar and the chat settings together")

        press("s", [.command, .control], in: window)
        await pause(0.9)
        check(!state.sidebarVisible && state.inspectorVisible, "Ctrl-Cmd-S hides the sidebar")
        check(WindowMemory.load().showChatList == false, "the sidebar choice is saved in window.json")
        refreshMenus()
        check(item("Show Sidebar") != nil, "the menu item now reads Show Sidebar")
        shot(window, "sidebar-hidden")
        press("s", [.command, .control], in: window)
        check(state.sidebarVisible, "Ctrl-Cmd-S shows it again")

        press("i", [.command, .option], in: window)
        await pause(0.9)
        check(!state.inspectorVisible && state.sidebarVisible, "Opt-Cmd-I hides the chat settings")
        check(AppSettings.load().showInspector == false, "the chat settings choice is saved in settings.json")
        shot(window, "chat-settings-hidden")
        press("i", [.command, .option], in: window)
        check(state.inspectorVisible, "Opt-Cmd-I shows it again")

        //Narrow shows one panel at a time, and the wide choices come back afterwards
        var narrow = wide
        narrow.size.width = LocaliseApp.MIN_WIDTH + 100
        window.setFrame(narrow, display: true)
        await pause(0.4)
        check(state.narrowWindow, "a window \(Int(narrow.width)) wide counts as narrow")
        check(state.sidebarVisible && !state.inspectorVisible, "a narrow window keeps the sidebar and puts the chat settings away")
        shot(window, "narrow-sidebar")
        press("i", [.command, .option], in: window)
        await pause(0.3)
        check(state.inspectorVisible && !state.sidebarVisible, "opening the chat settings in a narrow window closes the sidebar")
        shot(window, "narrow-chat-settings")
        press("i", [.command, .option], in: window)
        check(!state.inspectorVisible && !state.sidebarVisible, "closing it leaves both away")
        window.setFrame(wide, display: true)
        await pause(0.4)
        check(state.sidebarVisible && state.inspectorVisible, "wide again, both come back as they were chosen")

        state.screen = .discover
        refreshMenus()
        check(item("Hide Sidebar")?.isEnabled == true, "the sidebar's command works away from the chat screen")
        check(item("Show Chat Settings")?.isEnabled == false, "the chat settings' command is greyed out there")
        state.screen = .chat
        window.setFrame(before, display: true)
        await pause(0.3)
    }

    static func checkSettings(_ state: AppState) async
    {
        let before = state.settings
        if let model = state.selectedModel, let info = model.info
        {
            state.settings.preferredContext = 2048
            let small = state.plan(info: info, id: model.id).contextLength
            state.settings.preferredContext = 8192
            let large = state.plan(info: info, id: model.id).contextLength
            check(small == 2048 && large > small, "Preferred context length changes what a load will use (\(small), then \(large))")
        }
        else
        {
            print("SKIP  preferred context length: no model in this data folder to plan for")
        }

        state.settings.temperature = before.temperature
        state.settings.topP = before.topP
        let untouched = AppSettings()
        if before.temperature == untouched.temperature && before.topP == untouched.topP
        {
            check(state.chosenSampling.temperature == nil && state.chosenSampling.topP == nil, "untouched, Temperature and Top-p are left to the model")
        }
        state.settings.temperature = 0.25
        state.settings.topP = 0.5
        check(state.chosenSampling.temperature == 0.25 && state.chosenSampling.topP == 0.5, "Temperature and Top-p from Settings go into the next message")
        await pause(0.8)
        check(AppSettings.load().temperature == 0.25, "they are saved in settings.json")

        state.settings.systemPrompt = "Always answer in French."
        state.newConversation()
        check(state.userSystemPrompt == "Always answer in French.", "the default system prompt is used by a new chat")
        state.settings.systemPrompt = ""
        check(state.userSystemPrompt.isEmpty, "an empty one sends none")

        let usable = EngineCatalogue.selectable(state.engines)
        if usable.count > 1, let other = usable.first(where: { $0.id != state.engine?.id })
        {
            state.settings.engineID = other.id
            state.refreshEngines()
            check(state.engine?.id == other.id, "choosing an engine in Settings makes it the one in use (\(other.id))")
            state.settings.engineID = nil
            state.refreshEngines()
            check(state.engine != nil, "Automatic picks one again (\(state.engine?.id ?? "none"))")
        }
        else
        {
            print("SKIP  engine choice: only one engine fits this Mac here, so Settings does not show the row")
        }
        state.settings = before
        state.refreshEngines()
    }

    static func checkLooks(_ window: NSWindow, _ state: AppState) async
    {
        let before = (window.frame, NSApp.appearance, state.settings.forceDark)
        state.screen = .chat

        //A stand-in for the Mac's own setting
        state.settings.forceDark = false
        AppLook.system = NSAppearance(named: .aqua)
        AppLook.apply(alwaysDark: false)
        await pause(0.4)
        check(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua, "with a light system the window is light")
        shot(window, "light")
        state.settings.forceDark = true
        await pause(0.4)
        check(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua, "\"Always dark\" makes it dark on a light system")
        check(AppSettings.load().forceDark, "\"Always dark\" is saved in settings.json")
        shot(window, "always-dark")
        checkLook(window, dark: true, "always dark")
        state.settings.forceDark = false
        await pause(0.5)
        checkLook(window, dark: false, "always dark switched off again")
        shot(window, "always-dark-off")

        for screen in [Screen.settings, .tools, .models]
        {
            state.screen = screen
            for dark in [true, false, true, false]
            {
                AppLook.system = NSAppearance(named: dark ? .darkAqua : .aqua)
                AppLook.apply(alwaysDark: false)
                await pause(0.5)
                checkLook(window, dark: dark, "\(screen.rawValue) after the Mac went \(dark ? "dark" : "light")")
                shot(window, "look-\(screen.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))-\(dark ? "dark" : "light")")
            }
        }
        state.screen = .chat
        AppLook.system = NSAppearance(named: .darkAqua)
        AppLook.apply(alwaysDark: false)
        await pause(0.4)
        check(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua, "with a dark system the window is dark")
        AppLook.system = nil
        state.settings.forceDark = before.2
        NSApp.appearance = before.1

        var small = window.frame
        small.size = NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
        window.setFrame(small, display: true)
        await pause(0.5)
        check(window.frame.size == small.size, "the window can be made \(Int(small.width)) by \(Int(small.height))")
        for screen in Screen.allCases
        {
            state.screen = screen
            await pause(0.3)
            let name = screen.rawValue.lowercased().replacingOccurrences(of: " ", with: "-")
            shot(window, "smallest-\(name)")
        }
        if let content = window.contentView
        {
            check(content.frame.width <= small.width + 1, "the content fits the smallest window (it is \(Int(content.frame.width)) wide)")
        }
        state.screen = .chat
        window.setFrame(before.0, display: true)
        await pause(0.3)
    }

    //Any native control can be left in the old look
    static func checkLook(_ window: NSWindow, dark: Bool, _ when: String)
    {
        var behind: [String] = []
        var buttons = 0
        func look(_ view: NSView)
        {
            if view is NSPopUpButton { buttons += 1 }
            if (view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua) != dark { behind.append((view as? NSPopUpButton)?.title ?? "\(Swift.type(of: view))") }
            view.subviews.forEach(look)
        }
        window.contentView.map(look)
        var bright = -1.0
        if let view = window.contentView, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            bright = Double(bitmap.colorAt(x: bitmap.pixelsWide - 12, y: bitmap.pixelsHigh - 12)?.usingColorSpace(.sRGB)?.brightnessComponent ?? -1)
        }
        check(behind.isEmpty && bright >= 0 && (bright < 0.5) == dark,
              "\(when): the page and its \(buttons) menu buttons are \(dark ? "dark" : "light") (\(String(format: "%.2f", bright))\(behind.isEmpty ? "" : ", left behind: " + Set(behind).sorted().joined(separator: ", ")))")
    }

    static func checkMemory(_ window: NSWindow) async
    {
        guard let screen = window.screen?.visibleFrame else { return }
        let target = NSRect(x: screen.minX + 40, y: screen.minY + 30, width: LocaliseApp.MIN_WIDTH + 60, height: LocaliseApp.MIN_HEIGHT + 40)
        window.setFrame(target, display: true)
        //Saved a moment after the window stops moving
        let written = await SelfTest.wait(4) { WindowMemory.load().frame == window.frame }
        check(written, "moving and resizing the window is written to window.json (\(window.frame))")
        print("      run this again to see the window come back at that place")
    }

    static func checkFullScreen(_ window: NSWindow) async
    {
        window.toggleFullScreen(nil)
        let entered = await SelfTest.wait(6) { window.styleMask.contains(.fullScreen) }
        if !entered
        {
            print("SKIP  full screen: the window did not go full screen (this happens when the screen is locked)")
            return
        }
        await pause(1.0)
        check(true, "the window went full screen")
        shot(window, "full-screen")
        let saved = WindowMemory.load().frame
        window.toggleFullScreen(nil)
        let left = await SelfTest.wait(6) { !window.styleMask.contains(.fullScreen) }
        await pause(1.0)
        check(left, "the window came back out of full screen")
        check(WindowMemory.load().frame == saved || WindowMemory.load().frame == window.frame, "full screen is not remembered as the window's place")
    }

    static func type(_ text: String, in window: NSWindow) -> Bool
    {
        guard let editor = window.firstResponder as? NSTextView else { return false }
        editor.insertText(text, replacementRange: editor.selectedRange())
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: window.windowNumber, context: nil, characters: "\r",
                                           charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
        else { return false }
        window.sendEvent(event)
        return true
    }

    static func checkChatPage(_ window: NSWindow, _ state: AppState) async
    {
        guard let model = state.models.first(where: { $0.canBeLoaded }) else { return print("      no model in this folder, so the empty chat is not checked") }
        let ask = FileChooser.ask
        state.selectedModelID = model.id
        state.screen = .chat
        state.newConversation()
        state.settings.showInspector = false
        await pause(0.4)
        shot(window, "chat-empty")
        check(!state.inspectorVisible, "the chat settings start closed")

        //Pressed the way a screen reader does
        var asked: [FileChoice] = []
        let note = AppInfo.dataFolder.appendingPathComponent("a note.txt")
        try? "The kettle is blue.".write(to: note, atomically: true, encoding: .utf8)
        FileChooser.ask = { asked.append($0); return $0 == .documents ? [note] : [] }
        check(pressRow("Ask about a document", in: window), "Ask about a document can be pressed")
        _ = await SelfTest.wait(5) { !state.attachedDocuments.isEmpty }
        check(asked == [.documents] && state.attachedDocuments.count == 1, "it opens the document picker, and what was chosen is in the message box")
        await pause(0.3)
        shot(window, "chat-empty-document")
        state.attachedDocuments = []
        await pause(0.2)
        check(pressRow("Ask about a picture", in: window), "Ask about a picture can be pressed")
        await pause(0.5)
        if state.pictureRefusal == nil { check(asked == [.documents, .pictures], "it opens the picture picker") }
        else
        {
            let help = window.childWindows?.first { $0 !== PickerWindow.shared.window }
            check(asked == [.documents] && help != nil, "for a model that cannot see it says why: \(state.pictureRefusal ?? "")")
            if let help
            {
                shot(help, "chat-pictures-off")
                help.close()
            }
        }
        await pause(0.3)
        check(pressRow("Use a skill", in: window) && state.screen == .skills, "Use a skill goes to Skills")
        state.screen = .chat
        FileChooser.ask = ask

        state.settings.showAdvanced = false
        state.togglePanel(.inspector)
        await pause(0.4)
        shot(window, "chat-settings")
        let before = state.modelSettings(model.id)
        if let lengths = state.memoryLengths(for: model)
        {
            check(lengths.choice(for: before.contextLength) == .normal, "nothing chosen is Normal")
            for memory in [ChatMemory.short, .long] where lengths.offers(memory)
            {
                state.setMemory(memory, for: model)
                let now = state.modelSettings(model.id).contextLength
                check(now == lengths.length(memory) && state.estimate(for: model)?.contextLength == now && state.estimate(for: model)?.verdict != .tooBig,
                      "\(memory.name) is \(now ?? 0) tokens, and it fits")
            }
            state.setMemory(.normal, for: model)
            check(state.modelSettings(model.id) == before, "Normal leaves it to the planner again")
            state.updateModelSettings(model.id) { $0.contextLength = 6144 }
            check(state.memoryLengths(for: model)?.choice(for: 6144) == nil, "a length set by hand is none of the three")
            state.updateModelSettings(model.id) { $0.contextLength = before.contextLength }
        }
        check(state.current?.sampling == nil && state.current?.thinkingOff == nil && state.current?.systemPrompt == nil, "opening the panel chose nothing for the chat")
        state.settings.showAdvanced = true
        await pause(0.4)
        shot(window, "chat-settings-advanced")
        state.settings.showAdvanced = false
        state.togglePanel(.inspector)
    }

    //SwiftUI's parts are not views, so each is asked by name
    static func parts(of window: NSWindow) -> [NSObject]
    {
        var found: [NSObject] = []
        func walk(_ part: NSObject, depth: Int)
        {
            found.append(part)
            guard depth < 60, part.responds(to: #selector(NSView.accessibilityChildren)) else { return }
            for child in part.perform(#selector(NSView.accessibilityChildren))?.takeUnretainedValue() as? [NSObject] ?? [] { walk(child, depth: depth + 1) }
        }
        if let content = window.contentView { walk(content, depth: 0) }
        return found
    }

    private static func words(of part: NSObject) -> [String]
    {
        [#selector(NSView.accessibilityLabel), #selector(NSView.accessibilityTitle), #selector(NSView.accessibilityValue as (NSView) -> () -> Any?)].compactMap
        { part.responds(to: $0) ? part.perform($0)?.takeUnretainedValue() as? String : nil }
    }

    static func says(_ text: String, in window: NSWindow) -> Bool
    {
        parts(of: window).contains { words(of: $0).contains { $0.contains(text) } }
    }

    static func pressRow(_ text: String, in window: NSWindow) -> Bool
    {
        guard let row = parts(of: window).first(where: { part in words(of: part).contains { $0.hasPrefix(text) } && part.responds(to: #selector(NSView.accessibilityPerformPress)) }) else
        {
            return false
        }
        row.perform(#selector(NSView.accessibilityPerformPress))
        return true
    }

    static func checkModel(_ window: NSWindow, _ state: AppState) async
    {
        if state.selectedModel == nil { state.selectedModelID = state.models.first?.id }
        guard state.selectedModel != nil, state.engine != nil else
        {
            check(false, "a model and an engine are available for the model part")
            return
        }
        press("n", in: window)
        await pause(0.5)

        check(press("r", in: window), "Cmd-R is accepted")
        let loaded = await SelfTest.wait(120) { state.loadedModel != nil }
        check(loaded, "Cmd-R loaded \(state.selectedModel?.displayName ?? "the model")")
        guard loaded else { return }
        refreshMenus()
        check(item("Close Model")?.isEnabled == true, "Close Model is available once a model is loaded")
        shot(window, "model-loaded")

        //Only a tool can answer this, so the approval sheet opens
        window.makeKey()
        await pause(0.3)
        let composer = firstTextView(in: window.contentView)
        if window.firstResponder !== composer
        {
            print("      the message box did not hold the cursor, so the test put it there")
            window.makeFirstResponder(composer)
        }
        let hasTools = state.mcpStates.contains { $0.status == .running }
        let question = hasTools ? "What is today's secret word? Use the secret word tool to find out, then tell me the word."
                                : "Reply with the single word: pineapple"
        check(type(question, in: window), "text went into the message box")
        let started = await SelfTest.wait(10) { state.isGenerating }
        check(started, "Return sent the message")
        await pause(0.3)
        check(composer?.string.isEmpty == true, "the message box emptied")

        if hasTools
        {
            let asked = await SelfTest.wait(90) { state.pendingApproval != nil }
            check(asked, "the model asked to use a tool")
            if asked
            {
                let sheetUp = await SelfTest.wait(5) { window.attachedSheet != nil }
                check(sheetUp, "the approval sheet is attached to the window")
                await pause(0.8)
                if let sheet = window.attachedSheet { shot(sheet, "tool-approval-sheet") }
                //Return is Allow once
                if let sheet = window.attachedSheet,
                   let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: sheet.windowNumber, context: nil, characters: "\r",
                                                charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)
                {
                    sheet.sendEvent(event)
                }
                let answered = await SelfTest.wait(5) { state.pendingApproval == nil }
                check(answered, "Return on the sheet allowed the call")
                if !answered { state.resolveApproval(.allowOnce) }
                let closed = await SelfTest.wait(5) { window.attachedSheet == nil }
                check(closed, "the sheet went away")
            }
            await finishReply(state)
            let words = state.current?.messages.map(\.content).joined(separator: " ") ?? ""
            check(words.contains("tangerine-42"), "the tool's result is in the chat")
            check(lastReply(state).lowercased().contains("tangerine"), "the reply used it (\(lastReply(state).suffix(50)))")
        }
        else
        {
            print("SKIP  tool approval: no tool server is running in this data folder")
            await finishReply(state)
            check(lastReply(state).lowercased().contains("pineapple"), "the reply came back into the chat (\(lastReply(state).suffix(50)))")
        }
        await pause(0.5)
        shot(window, "after-reply")

        let count = state.current?.messages.count ?? 0
        if window.firstResponder !== composer
        {
            print("      after the reply the cursor was not back in the message box, so the test put it there")
            window.makeFirstResponder(composer)
        }
        _ = type("Say hello in French, in one short sentence.", in: window)
        _ = await SelfTest.wait(10) { state.isGenerating }
        await finishReply(state)
        check((state.current?.messages.count ?? 0) >= count + 2 && !lastReply(state).isEmpty, "a second message got its reply (\(lastReply(state).suffix(50)))")

        check(press("e", in: window), "Cmd-E is accepted")
        let closed = await SelfTest.wait(15) { state.loadedModel == nil }
        check(closed, "Cmd-E closed the model")
        await pause(0.2) //The menu follows a moment later
        press("r", in: window)
        guard await SelfTest.wait(120, until: { state.loadedModel != nil }) else
        {
            check(false, "the model loaded a second time")
            return
        }

        //The script that runs this checks nothing is left running
        _ = type("Write a very long story about a lighthouse keeper, at least two thousand words.", in: window)
        let writing = await SelfTest.wait(20) { state.isGenerating }
        check(writing, "a long reply is being written")
        await pause(1.5)
        print(SelfTest.failures == 0 ? "\nWindow self-test passed so far; quitting mid-reply now" : "\nWindow self-test FAILED (\(SelfTest.failures)); quitting mid-reply now")
        quitCode = SelfTest.failures == 0 ? 0 : 1
        NSApp.terminate(nil)
        await pause(10)
    }

    static func checkReplies(_ window: NSWindow, _ state: AppState) async
    {
        guard let model = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }), let main = state.engine else
        {
            check(false, "the pretend model is there: make the data folder with Tests/stub_engine.py first")
            return
        }
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown && state.otherEngineHelp.count == state.enginePool.companions(of: main).count }
        guard let screen = window.screen?.visibleFrame else { return }
        window.setFrame(NSRect(x: screen.minX + 20, y: screen.minY + 20, width: min(screen.width - 40, 1280), height: min(screen.height - 40, 820)), display: true)
        state.selectedModelID = model.id
        state.settings.perModel = [:]
        (state.settings.showInspector, state.settings.showAdvanced) = (true, true)
        state.screen = .chat
        await pause(0.5)
        shot(window, "replies-1-automatic")
        state.updateModelSettings(model.id) { $0.chooseLayering("steady") }
        await pause(0.3)
        shot(window, "replies-2-chosen")

        press("r", in: window)
        _ = await SelfTest.wait(5) { if case .loading = state.loadState { return true } else { return false } }
        await pause(0.4)
        shot(window, "replies-3-loading")
        let loaded = await SelfTest.wait(20) { state.loadedModel != nil }
        check(loaded && state.loadedModel?.estimate.layoutID == "steady", "loaded the way that was chosen: \(state.loadedModel?.estimate.layoutName ?? "not loaded")")
        guard loaded else { return }
        await pause(0.5)
        shot(window, "replies-4-loaded")
        press("n", in: window)
        await pause(0.4)

        let composer = firstTextView(in: window.contentView)
        func place() -> CGRect { composer.map { $0.convert($0.bounds, to: nil) } ?? .zero }
        window.makeFirstResponder(composer)
        check(type("Show me one of everything", in: window), "text went into the message box")
        let thinking = await SelfTest.wait(5) { state.live.message?.reasoning?.isEmpty == false }
        check(thinking, "the model's thinking arrives")
        await pause(0.8)
        let resting = place()
        shot(window, "replies-5-thinking")
        //The message box must not move while the page fills
        var moved = 0
        var seen = 0
        while state.isGenerating, seen < 400
        {
            if place() != resting { moved += 1 }
            seen += 1
            if seen == 40 { shot(window, "replies-6-writing") }
            await pause(0.05)
        }
        check(seen > 20 && moved == 0, "the message box held still while the reply was written (moved in \(moved) of \(seen) looks)")
        //Nothing may jump when the finished reply takes over
        var gaps: [Int] = []
        for _ in 0..<60
        {
            gaps.append(below(window))
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        check(lastReply(state).contains("the quickest"), "the whole reply arrived")
        shot(window, "replies-7-finished")
        check(!blank(window), "the finished reply is drawn")
        check(gaps.allSatisfy { abs($0) < 60 }, "the end of the reply stays in view as it finishes (at most \(gaps.max() ?? 0) points below)")
        if let scroll = transcript(in: window.contentView)
        {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, (scroll.documentView?.frame.height ?? 0) - scroll.documentVisibleRect.height - 460)))
            scroll.reflectScrolledClipView(scroll.contentView)
            await pause(0.4)
            shot(window, "replies-8-scrolled-up")
        }

        let figures = state.settings.showFigures
        check((state.current?.messages.last?.thoughtSeconds ?? -1) >= 0, "how long it thought is kept: \(state.current?.messages.last?.thoughtSeconds ?? -1) s")
        state.settings.showFigures = true
        await pause(0.4)
        check(says("tokens a second", in: window), "with the figures on, the speed is under the reply")
        func headed(_ name: String) -> Bool { parts(of: window).contains { words(of: $0).contains(name) } }
        check(state.current?.messages.last?.modelName == model.displayName && !headed(model.displayName) && headed(state.name(of: model)),
              "the reply is headed \(state.name(of: model)), and the file name is what is kept")
        shot(window, "replies-7-figures")
        state.settings.showFigures = false
        await pause(0.4)
        check(!says("tokens a second", in: window), "with them off it is not")
        shot(window, "replies-7-no-figures")
        state.settings.showFigures = figures

        if let chat = state.current
        {
            check(state.canLimitThinking && state.thinkingLimit(for: chat)?.choice == nil, "thinking can be limited, and starts on Automatic")
            state.setThinkingLimit(3000)
            await pause(0.3)
            check(state.current.flatMap { state.thinkingLimit(for: $0) }?.request(used: 0)["reasoning_budget_tokens"] == .number(3000), "a chosen limit goes with the next message")
            state.setThinkingLimit(1000)
            window.makeFirstResponder(composer)
            _ = type("Please never stop thinking", in: window)
            _ = await SelfTest.wait(5) { state.isGenerating }
            await finishReply(state)
            await pause(0.4)
            check(lastReply(state).contains("Here is the answer"), "a model that would think for ever answers at the limit")
            check(ThinkingLimit.cutShort(state.current?.messages.last?.reasoning ?? ""), "and its thinking is marked as stopped there")
            shot(window, "replies-8-limit")
            state.setThinkingLimit(nil)
        }

        window.makeFirstResponder(composer)
        _ = type("Please read the whole book", in: window)
        let halfway = await SelfTest.wait(5) { state.live.reading?.progress.processed == 60000 }
        check(halfway && state.live.reading?.progress.words() == "Reading the chat, 50% · about 9 min left", "a long read says how far it is: \(state.live.reading?.progress.words() ?? "nothing")")
        await pause(0.1)
        shot(window, "replies-8-reading")
        await finishReply(state)
        check(state.live.reading == nil && lastReply(state).contains("The book was read"), "and is gone once the reply is there")

        state.setThinking(false)
        check(state.current.flatMap { state.thinkingLimit(for: $0) } == nil, "with Thinking off there is nothing to limit")
        window.makeFirstResponder(composer)
        _ = type("And everything again, please", in: window)
        _ = await SelfTest.wait(5) { state.isGenerating }
        await finishReply(state)
        check(state.current?.messages.last?.reasoning == nil && !lastReply(state).isEmpty, "with Thinking off the reply comes without any")

        window.makeFirstResponder(composer)
        _ = type("Write a very long story", in: window)
        //The longest the window was stuck for, which is a stutter
        var longest = 0.0
        while (state.live.message?.content.count ?? 0) < 8000, state.isGenerating
        {
            let asked = Date()
            try? await Task.sleep(nanoseconds: 5_000_000)
            longest = max(longest, Date().timeIntervalSince(asked))
        }
        check(longest < 0.25, String(format: "the window never stuttered while a long reply was written (longest pause %.0f ms)", longest * 1000))
        check(below(window) < 60, "a message sent lower down is followed too (\(below(window)) points below)")
        shot(window, "replies-9-writing-long")
        //Scrolled up, the page must stay put while more arrives
        if let scroll = transcript(in: window.contentView)
        {
            let top = max(0, scroll.documentVisibleRect.minY - 250)
            for step in 1...10
            {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: top + CGFloat(10 - step) * 25))
                scroll.reflectScrolledClipView(scroll.contentView)
                await pause(0.016)
            }
            await pause(0.3)
            let (start, gap) = (scroll.documentVisibleRect.minY, below(window))
            await pause(1.0)
            check(abs(scroll.documentVisibleRect.minY - start) < 5 && below(window) > gap + 100,
                  "scrolled up while a reply is written, the page stays put (\(Int(start)), then \(Int(scroll.documentVisibleRect.minY)); the end is \(below(window)) points below)")
            shot(window, "replies-9-reading-back")
        }
        refreshMenus()
        check(press(".", in: window), "Cmd-. is accepted while a reply is written")
        let stopped = await SelfTest.wait(3) { !state.isGenerating }
        await pause(0.4)
        check(stopped && lastReply(state).contains("Line 1 of a story"), "it stopped, and what had arrived is kept")
        check(state.current?.messages.last?.error == nil, "stopping is not shown as a failure")
        check(!blank(window), "the page is drawn after Stop")
        state.settings.showFigures = false
        await pause(0.4)
        check(says(MessageStats.STOPPED, in: window), "that it was stopped is said without the figures too")
        state.settings.showFigures = figures

        state.settings.showAdvanced = false
        state.setMemory(.short, for: model)
        await pause(0.4)
        check(state.needsReload && says("Counts once the model is opened again", in: window), "a shorter memory says that the model must be opened again")
        shot(window, "replies-10-memory-short")
        state.setMemory(.normal, for: model)
        check(!state.needsReload, "and Normal again needs nothing")
        state.settings.showAdvanced = true
        shot(window, "replies-10-stopped")

        var small = window.frame
        small.size = NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
        window.setFrame(small, display: true)
        await pause(0.5)
        check(!blank(window), "the page is drawn after the window changed size")
        shot(window, "replies-11-smallest")
        let before = (NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        NSApp.appearance = NSAppearance(named: .aqua)
        await pause(0.5)
        shot(window, "replies-12-smallest-light")

        //This engine dies part way through its reply
        state.updateModelSettings(model.id) { $0.chooseLayering("tiered") }
        await state.load(model)
        check(state.loadedModel != nil, "the experimental way loaded")
        await pause(0.3)
        window.makeFirstResponder(composer)
        _ = type("Hello", in: window)
        let failed = await SelfTest.wait(10) { state.lastFailure != nil }
        await pause(0.5)
        check(below(window) < 60 && !blank(window), "the reply that was cut off is in view (\(below(window)) points below, \(blank(window) ? "blank" : "drawn"))")
        check(failed && state.lastFailure?.offersAutomatic == true, "it failed, and the way back is offered")
        shot(window, "replies-13-failed")
        check(says("\(state.name(of: model)) is not open", in: window) && !says("\(model.displayName) is not open", in: window), "the banner names the model as the bar does")
        NSApp.appearance = before.0
        state.settings.forceDark = before.1
    }

    static func below(_ window: NSWindow) -> Int
    {
        guard let scroll = transcript(in: window.contentView) else { return .max }
        return Int((scroll.documentView?.frame.maxY ?? 0) - scroll.documentVisibleRect.maxY)
    }

    //One flat colour means the list lost its place and drew nothing
    static func blank(_ window: NSWindow) -> Bool
    {
        guard let scroll = transcript(in: window.contentView),
              let bitmap = scroll.bitmapImageRepForCachingDisplay(in: scroll.bounds) else { return true }
        scroll.cacheDisplay(in: scroll.bounds, to: bitmap)
        var shades: Set<Int> = []
        for y in stride(from: 40, to: bitmap.pixelsHigh - 40, by: 3)
        {
            for x in stride(from: 40, to: bitmap.pixelsWide / 2, by: 7)
            {
                if let colour = bitmap.colorAt(x: x, y: y) { shades.insert(Int(colour.brightnessComponent * 20)) }
            }
        }
        return shades.count < 2
    }

    //The tallest one that is not a text box
    static func transcript(in view: NSView?) -> NSScrollView?
    {
        var found: [NSScrollView] = []
        func look(_ view: NSView)
        {
            if let scroll = view as? NSScrollView, !(scroll.documentView is NSTextView) { found.append(scroll) }
            for child in view.subviews { look(child) }
        }
        if let view { look(view) }
        return found.max { $0.frame.width < $1.frame.width }
    }

    static var quitCode: Int32 = 0

    //Allows a tool request nobody asked for, and says so
    static func finishReply(_ state: AppState, seconds: Double = 120) async
    {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline
        {
            if state.pendingApproval != nil
            {
                print("      the model asked for another tool call, which the test allowed")
                state.resolveApproval(.allowOnce)
            }
            else if !state.isGenerating
            {
                return
            }
            await pause(0.2)
        }
    }

    static func lastReply(_ state: AppState) -> String
    {
        state.current?.messages.last { $0.role == .assistant }?.content ?? ""
    }

    static func firstTextView(in view: NSView?) -> NSTextView?
    {
        guard let view else { return nil }
        if let text = view as? NSTextView, text.isEditable { return text }
        for child in view.subviews
        {
            if let found = firstTextView(in: child) { return found }
        }
        return nil
    }
}

import SwiftUI
import AppKit

//Saves a picture of every screen. Uses made up data and an off screen window, never the real data folder

@MainActor
enum Snapshot
{
    static let FULL = NSSize(width: LocaliseApp.DEFAULT_WIDTH, height: LocaliseApp.DEFAULT_HEIGHT)
    static let SMALLEST = NSSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT)
    static let NARROW = NSSize(width: 1000, height: 700)
    static let LOADING_FOR: Double = 11.5
    static var size = FULL

    //Allowed past the edge of the screen
    final class OffscreenWindow: NSWindow
    {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect
        {
            frameRect
        }
    }

    static func run(folder: URL)
    {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory) //No Dock icon, and never takes the keyboard
        Task
        { @MainActor in
            await take(folder: folder)
            exit(0)
        }
        app.run()
    }

    static func pause(_ seconds: Double) async
    {
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    //Always the same path, because Settings shows it
    static var workFolder: URL
    {
        FileManager.default.temporaryDirectory.appendingPathComponent("localise-snapshot", isDirectory: true)
    }

    static func waitForTurn()
    {
        try? FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)
        let lock = open(workFolder.appendingPathComponent("lock").path, O_CREAT | O_RDWR, 0o644)
        if lock >= 0 { flock(lock, LOCK_EX) } //A second run waits here until the first one ends
    }

    static func use(home: URL)
    {
        setenv("LOCALISE_HOME", home.path, 1)
        setenv("LOCALISE_ENGINES", home.appendingPathComponent("no-engines-here").path, 1)
        //Nothing listens on this port, so no screen can reach the internet
        setenv("LOCALISE_HF_HOST", "http://127.0.0.1:9", 1)
    }

    static func take(folder: URL) async
    {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        waitForTurn()
        Theme.stillOverride = true //Moving parts would look different on every run
        await takeSample(folder: folder)
        await takeLayerings(folder: folder)
        await takeFromDisk(folder: folder)
        await takeVision(folder: folder)
        await takeFirstRun(folder: folder)
        await takePages(folder: folder)
        print("Saved pictures to \(folder.path)")
    }

    static func makeWindow(_ state: AppState, appearance: NSAppearance.Name = .darkAqua) -> (OffscreenWindow, NSHostingView<AnyView>)
    {
        let window = OffscreenWindow(contentRect: NSRect(x: -4000, y: -4000, width: size.width, height: size.height),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: AnyView(RootView().environmentObject(state)))
        host.sizingOptions = [] //Stops the content resizing the window
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        window.orderBack(nil)
        return (window, host)
    }

    static func takeSample(folder: URL) async
    {
        let home = workFolder.appendingPathComponent("home", isDirectory: true)
        SnapshotFixture.build(home: home, now: Date())
        use(home: home)

        let state = AppState()
        state.settings.showFigures = false
        state.ramBytes = SnapshotFixture.RAM_BYTES
        state.memorySpeed = SnapshotFixture.SPEED
        state.engines = [SnapshotFixture.engine]
        state.engine = SnapshotFixture.engine
        state.selectedModelID = state.models.first { $0.fileName.contains("Compass-3B") }?.id

        //Pretends a model is loaded, with no engine behind it
        if let model = state.selectedModel, let estimate = state.estimate(for: model)
        {
            let engine = SnapshotFixture.engine
            let options = state.launchOptions(model: model, estimate: estimate, engine: engine, port: 52000, blockCount: model.info?.blockCount ?? 0)
            let loaded = LoadedModel(modelID: model.id, displayName: model.displayName, contextLength: estimate.contextLength,
                                     estimate: estimate, host: "127.0.0.1", port: 52000, loadSeconds: 6.4, supportsTools: true,
                                     engineID: engine.id, options: options)
            state.loadState = .loaded(loaded)
            state.engineLog = SnapshotFixture.ENGINE_LOG
            state.engineMemoryBytes = estimate.totalBytes
        }

        //Already filled in, so Discover does not search
        state.searchResults = SnapshotFixture.searchResults
        state.repoFilesFor = SnapshotFixture.FILES_REPO
        state.repoFiles = SnapshotFixture.repoFiles

        await settle { state.mcpStates.count == 3 && !state.mcpStates.contains { $0.status == .starting } }

        let (window, host) = makeWindow(state)
        state.currentID = state.conversations.max { $0.messages.count < $1.messages.count }?.id
        await save(host, folder, "chat-dark")
        state.settings.showInspector = true
        await save(host, folder, "chat-settings")
        (state.settings.showAdvanced, state.settings.showFigures) = (true, true)
        await save(host, folder, "chat-settings-advanced")
        (state.settings.showAdvanced, state.settings.showFigures) = (false, false)

        //A new window, because pop-up buttons keep the old text colour when the look changes
        let (lightWindow, lightHost) = makeWindow(state, appearance: .aqua)
        await save(lightHost, folder, "chat-settings-light")
        state.settings.showInspector = false
        await save(lightHost, folder, "chat-light")
        let shown = state.currentID
        state.currentID = nil
        await save(lightHost, folder, "chat-empty-light")
        await save(host, folder, "chat-empty")
        state.togglePanel(.sidebar)
        await save(host, folder, "sidebar-hidden")
        state.togglePanel(.sidebar)
        state.currentID = shown
        lightWindow.orderOut(nil)

        for (screen, name) in [(Screen.discover, "discover"), (.models, "my-models"), (.tools, "tools"), (.skills, "skills"),
                               (.developer, "developer"), (.settings, "settings")]
        {
            state.screen = screen
            await save(host, folder, name)
        }

        state.screen = .chat
        size = SMALLEST
        await save(host, folder, "chat-smallest")
        size = NARROW
        await save(host, folder, "chat-narrow")
        size = FULL

        await takeMoments(state, host, window, folder)

        window.contentView = host
        let call = ToolCall(id: "call_1", name: "notes__read_note", arguments: "{\"name\":\"bridge-trip\"}")
        let approval = ToolApproval(call: call, server: "notes", tool: "read_note", prettyArguments: "{\n  \"name\" : \"bridge-trip\"\n}")
        await save(overlay(state, ToolApprovalSheet(approval: approval)), folder, "tool-approval", window: window)

        if let model = state.models.first(where: { $0.fileName.contains("Atlas-35B") }), let info = model.info
        {
            state.loadState = .unloaded
            state.selectedModelID = model.id
            let estimate = FitCalculator.estimate(info: info, contextLength: 32768, gpuLayers: info.offloadableLayers, budget: state.budget)
            state.loadState = .needsConfirmation(modelID: model.id, estimate: estimate)
            await save(overlay(state, LoadWarningSheet()), folder, "load-warning", window: window)
            state.loadState = .needsConfirmation(modelID: model.id, estimate: estimate, short: MemoryShortage(needed: 18_800_000_000, free: 9_100_000_000))
            await save(overlay(state, LoadWarningSheet()), folder, "load-short", window: window)
        }
        state.loadState = .unloaded
        state.shutDown()
        window.orderOut(nil)
    }

    //Each state is put back afterwards, so later pictures are not affected
    static func takeMoments(_ state: AppState, _ host: NSHostingView<AnyView>, _ window: NSWindow, _ folder: URL) async
    {
        guard let loaded = state.loadedModel else { return }

        state.settings.showInspector = true
        state.updateModelSettings(loaded.modelID) { $0.contextLength = loaded.contextLength == 8192 ? 4096 : 8192 }
        await save(host, folder, "reload-due")
        state.updateModelSettings(loaded.modelID) { $0.contextLength = nil }
        state.settings.showInspector = false

        await takePicking(state, host, window, folder)

        state.screen = .models
        if let item = state.downloads.first
        {
            let (was, speed) = (item.state, item.bytesPerSecond)
            item.state = .downloading
            item.bytesPerSecond = 24_000_000
            await save(host, folder, "downloading")
            item.state = was
            item.bytesPerSecond = speed
        }

        state.screen = .chat
        state.loadState = .loading(modelID: loaded.modelID, progress: 0)
        state.engineReport.phase = .readingWeights
        state.loadStarted = Date().addingTimeInterval(-LOADING_FOR)
        await save(host, folder, "loading")
        state.loadStarted = nil
        state.engineReport = EngineLogReport()

        let reason = "The engine stopped while it was reading the model. The file may be damaged, or there was not enough memory for it."
        state.lastFailure = LoadFailure(message: reason, log: SnapshotFixture.ENGINE_LOG.prefix(2).joined(separator: "\n"),
                                        modelName: loaded.displayName)
        state.loadState = .failed(reason)
        await save(host, folder, "load-failed")
        state.lastFailure = nil
        state.loadState = .loaded(loaded)
    }

    static func takePicking(_ state: AppState, _ host: NSHostingView<AnyView>, _ window: NSWindow, _ folder: URL) async
    {
        guard let loaded = state.loadedModel, let model = state.selectedModel else { return }
        for (index, used) in state.models.enumerated().dropLast(2) where used.id != model.id
        {
            state.settings.modelUse[used.id] = ModelUse(lastLoaded: Date().addingTimeInterval(-86_400 * Double(index + 1)), seconds: 12, way: nil)
        }
        state.settings.modelUse[model.id] = ModelUse(lastLoaded: Date(), seconds: 6.4, way: nil)

        await savePicker(state, .menu, folder, "model-menu", window)
        await savePicker(state, .list, folder, "model-picker-loaded", window)
        await savePicker(state, .settings(modelID: model.id, fromList: true), folder, "load-settings", window)
        size = SMALLEST
        await savePicker(state, .menu, folder, "model-menu-smallest", window)
        await savePicker(state, .list, folder, "model-picker-smallest", window)
        await savePicker(state, .settings(modelID: model.id, fromList: true), folder, "load-settings-smallest", window)
        size = FULL
        let (lightWindow, _) = makeWindow(state, appearance: .aqua)
        await savePicker(state, .menu, folder, "model-menu-light", lightWindow)
        await savePicker(state, .list, folder, "model-picker-light", lightWindow)
        await savePicker(state, .settings(modelID: model.id, fromList: true), folder, "load-settings-light", lightWindow)
        lightWindow.orderOut(nil)

        state.loadState = .unloaded
        await savePicker(state, .list, folder, "model-picker", window)
        window.contentView = host
        await save(host, folder, "nothing-loaded")
        size = SMALLEST
        await save(host, folder, "nothing-loaded-smallest")
        size = FULL
        let chat = state.currentID
        state.currentID = nil
        await save(host, folder, "nothing-loaded-new-chat")
        let (uses, last) = (state.settings.modelUse, state.settings.lastModelID)
        (state.settings.modelUse, state.settings.lastModelID, state.selectedModelID) = ([:], nil, nil)
        await save(host, folder, "nothing-chosen")
        (state.settings.modelUse, state.settings.lastModelID, state.selectedModelID) = (uses, last, model.id)
        state.currentID = chat

        state.draft.text = "What time does the last train back leave, and is there one after it on a Sunday?"
        if let chat { _ = state.waiting.hold(WaitingMessage(text: state.draft.text, chat: chat)) }
        state.engineReport.phase = .readingWeights
        state.loadStarted = Date().addingTimeInterval(-LOADING_FOR)
        state.expectedSeconds = 41
        state.loadState = .loading(modelID: model.id, progress: 0)
        await save(host, folder, "message-waiting")
        size = SMALLEST
        await save(host, folder, "message-waiting-smallest")
        size = FULL
        await savePicker(state, .list, folder, "model-picker-loading", window)
        window.contentView = host
        state.loadState = .loading(modelID: model.id, progress: 0.42)
        await save(host, folder, "loading-measured")
        state.settleWaiting(.stopped)
        state.draft.text = ""
        state.loadStarted = nil
        state.expectedSeconds = nil
        state.engineReport = EngineLogReport()
        state.loadState = .loaded(loaded)
        window.contentView = host
    }

    static func takeLayerings(folder: URL) async
    {
        let home = workFolder.appendingPathComponent("layered", isDirectory: true)
        SnapshotFixture.buildLayered(home: home)
        let engines = SnapshotFixture.layeredEngines(home: home)
        guard engines.count == 2 else
        {
            print("SKIP  layerings: this build carries no engines for the Intel Mac")
            return
        }
        use(home: home)

        let state = AppState()
        (state.settings.showInspector, state.settings.showAdvanced) = (true, true)
        state.ramBytes = SnapshotFixture.RAM_BYTES
        state.memorySpeed = SnapshotFixture.SPEED
        state.engines = engines
        state.engine = engines[0]
        state.selectedModelID = state.models.first?.id
        guard let model = state.selectedModel else { return }

        let (window, host) = makeWindow(state)
        await save(host, folder, "layering-automatic")
        state.updateModelSettings(model.id) { $0.chooseLayering("tiered") }
        await save(host, folder, "layering-chosen")
        let (lightWindow, lightHost) = makeWindow(state, appearance: .aqua)
        await save(lightHost, folder, "layering-chosen-light")
        lightWindow.orderOut(nil)
        size = SMALLEST
        await save(host, folder, "layering-smallest")
        size = FULL
        await savePicker(state, .settings(modelID: model.id, fromList: false), folder, "layering-settings", window)
        size = SMALLEST
        await savePicker(state, .settings(modelID: model.id, fromList: false), folder, "layering-settings-smallest", window)
        size = FULL
        await savePicker(state, .list, folder, "layering-picker", window)
        window.contentView = host

        if let estimate = state.estimate(for: model)
        {
            let options = state.launchOptions(model: model, estimate: estimate, engine: engines[0], port: 52000, blockCount: model.info?.blockCount ?? 0)
            state.loadState = .loaded(LoadedModel(modelID: model.id, displayName: model.displayName, contextLength: estimate.contextLength,
                                                  estimate: estimate, host: "127.0.0.1", port: 52000, loadSeconds: 41, supportsTools: true,
                                                  engineID: engines[1].id, options: options))
            await save(host, folder, "layering-loaded")
            let reason = EngineFailure.describe("The graphics card gave an error and the engine stopped.", layering: estimate.layering)
            state.lastFailure = LoadFailure(message: reason, log: "sample: command buffer 0 failed", modelName: model.displayName,
                                            modelID: model.id, offersAutomatic: true)
            state.loadState = .failed(reason)
            await save(host, folder, "layering-failed")
            size = SMALLEST
            await save(host, folder, "layering-failed-smallest")
            size = FULL
        }
        state.loadState = .unloaded
        state.shutDown()
        window.orderOut(nil)
    }

    //A model bigger than the memory of a 16 GB Mac with Apple silicon
    static func takeFromDisk(folder: URL) async
    {
        let home = workFolder.appendingPathComponent("from-disk", isDirectory: true)
        SnapshotFixture.buildLayered(home: home)
        use(home: home)

        let state = AppState()
        var engine = SnapshotFixture.engine
        (engine.manifest.id, engine.manifest.backend, engine.manifest.gpu) = ("macos-arm64-metal", "metal", nil)
        (state.settings.showInspector, state.settings.showAdvanced) = (true, true)
        state.ramBytes = 16 * MemoryBudget.GIGABYTE
        state.memorySpeed = MemorySpeed(chip: "Apple M4")
        state.engines = [engine]
        state.engine = engine
        state.engineCapabilities = EngineCapabilities.parse(help: "--moe-disk-mib N  keep\n--threads N  threads\n")
        state.selectedModelID = state.models.first?.id
        guard let model = state.selectedModel, let estimate = state.estimate(for: model), estimate.strategy == .fromDisk else
        {
            print("SKIP  from the SSD: only a Mac with Apple silicon plans this")
            return
        }

        let (window, host) = makeWindow(state)
        await save(host, folder, "disk-chat")
        await savePicker(state, .settings(modelID: model.id, fromList: false), folder, "disk-settings", window)
        size = SMALLEST
        await savePicker(state, .settings(modelID: model.id, fromList: false), folder, "disk-settings-smallest", window)
        size = FULL
        await savePicker(state, .list, folder, "disk-picker", window)
        state.shutDown()
        window.orderOut(nil)
    }

    static func takeVision(folder: URL) async
    {
        let home = workFolder.appendingPathComponent("vision", isDirectory: true)
        guard let picture = SnapshotFixture.buildVision(home: home, now: Date()) else { return print("FAIL  vision: no sample picture") }
        use(home: home)
        let state = AppState()
        state.settings.showInspector = false
        state.ramBytes = SnapshotFixture.RAM_BYTES
        state.memorySpeed = SnapshotFixture.SPEED
        var engine = SnapshotFixture.engine
        engine.manifest.pictures = .init(.init(normalTokens: 384, fullTokens: 1024, reservedTokens: nil, onCard: nil, workingMB: 1162, measuredOn: nil))
        engine.manifest.reasoning = .init(.init(offRequestBody: JSONValue.parse(Data(#"{"chat_template_kwargs":{"enable_thinking":false}}"#.utf8))))
        state.engines = [engine]
        state.engine = engine
        state.currentID = state.conversations.first?.id

        func loaded(_ name: String, sees: Bool) -> LoadedModel?
        {
            state.selectedModelID = state.models.first { $0.fileName.contains(name) }?.id
            guard let model = state.selectedModel, let estimate = state.estimate(for: model) else { return nil }
            let options = state.launchOptions(model: model, estimate: estimate, engine: engine, port: 52000, blockCount: model.info?.blockCount ?? 0)
            return LoadedModel(modelID: model.id, displayName: model.displayName, contextLength: estimate.contextLength, estimate: estimate,
                               host: "127.0.0.1", port: 52000, loadSeconds: 9, supportsTools: true, engineID: engine.id, options: options, seesPictures: sees)
        }

        await settle { state.mcpStates.count == 3 && !state.mcpStates.contains { $0.status == .starting } }
        guard let seeing = loaded("Lantern", sees: true) else { return print("FAIL  vision: no sample model") }
        state.loadState = .loaded(seeing)
        let (window, host) = makeWindow(state)
        await save(host, folder, "vision-transcript")
        let (lightWindow, lightHost) = makeWindow(state, appearance: .aqua)
        var detailed = picture
        detailed.id = UUID()
        detailed.name = "receipt.jpg"
        detailed.fullDetail = true
        state.attached = [picture, detailed]
        await save(host, folder, "vision-attached")
        await save(lightHost, folder, "vision-attached-light")
        state.setThinkingLevel("xhigh")
        await save(host, folder, "vision-thinking-harder")
        state.setThinkingLevel("high")
        lightWindow.orderOut(nil)
        for (size, name) in [(SMALLEST, "vision-attached-smallest"), (NARROW, "vision-attached-narrow")]
        {
            self.size = size
            await save(host, folder, name)
        }
        size = FULL
        state.attached = []

        if let chat = state.currentID
        {
            let index = state.conversations.firstIndex { $0.id == chat } ?? 0
            let answer = state.conversations[index].messages.removeLast()
            state.isGenerating = true
            state.live.picturesToRead = 1
            var starting = ChatMessage(role: .assistant)
            starting.modelName = seeing.displayName
            starting.date = Date().addingTimeInterval(-LOADING_FOR)
            state.live.begin(starting, in: chat)
            await save(host, folder, "vision-reading")
            state.live.reset()
            state.isGenerating = false
            state.conversations[index].messages.append(answer)
            if let shown = state.current?.messages.first?.pictures?.first
            {
                state.view(shown)
                if let viewed = state.viewedPicture
                {
                    state.viewedPicture = nil
                    await save(overlay(state, PictureViewer(picture: viewed)), folder, "vision-viewer", window: window)
                    window.contentView = host
                }
            }
        }
        state.screen = .models
        if let lacking = state.models.first(where: { $0.fileName.contains("Heron") })
        {
            let file = HFModelFile(name: "mmproj-BF16.gguf", quantisation: "BF16", parts: [HFFile(path: "mmproj-BF16.gguf", size: 902_822_144)], kind: .projector)
            state.pictureOffers["\(lacking.publisher)/\(lacking.repository)"] = .file(file)
        }
        await save(host, folder, "vision-models")
        state.screen = .chat
        await savePicker(state, .list, folder, "vision-picker", window)
        await savePicker(state, .settings(modelID: seeing.modelID, fromList: true), folder, "vision-settings", window)
        window.contentView = host

        if let blind = loaded("Heron", sees: false)
        {
            state.loadState = .loaded(blind)
            await save(host, folder, "vision-missing-file")
            await save(panel(state, VisionHelp()), folder, "vision-help", window: window)
            window.contentView = host
        }

        state.screen = .discover
        state.searchResults = SnapshotFixture.visionResults
        state.repoFilesFor = SnapshotFixture.FILES_REPO
        state.repoFiles = SnapshotFixture.repoFiles
        state.repoExtras = SnapshotFixture.repoExtras
        state.repoInfo = SnapshotFixture.visionInfo
        await save(host, folder, "vision-discover")
        state.loadState = .unloaded
        state.shutDown()
        window.orderOut(nil)
    }

    static func takeFirstRun(folder: URL) async
    {
        let home = workFolder.appendingPathComponent("first-run", isDirectory: true)
        SnapshotFixture.buildEmpty(home: home)
        use(home: home)

        let state = AppState()
        state.ramBytes = SnapshotFixture.RAM_BYTES
        state.memorySpeed = SnapshotFixture.SPEED
        state.engines = []
        state.engine = nil
        state.searchResults = SnapshotFixture.searchResults
        state.repoFilesFor = SnapshotFixture.FILES_REPO
        state.repoFiles = SnapshotFixture.repoFiles

        let (window, host) = makeWindow(state)
        for screen in Screen.allCases
        {
            state.screen = screen
            let name = screen.rawValue.lowercased().replacingOccurrences(of: " ", with: "-")
            await save(host, folder, "first-run-\(name)")
        }
        state.shutDown()
        window.orderOut(nil)
    }

    static func settle(_ condition: () -> Bool) async
    {
        for _ in 0..<100
        {
            if condition() { return }
            await pause(0.1)
        }
    }

    static func overlay<Sheet: View>(_ state: AppState, _ sheet: Sheet) -> NSHostingView<AnyView>
    {
        let view = ZStack
        {
            RootView().environmentObject(state)
            Theme.scrim
            sheet
                .environmentObject(state)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .shadow(color: .black.opacity(0.5), radius: 30, y: 10)
        }
        let host = NSHostingView(rootView: AnyView(view))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    static func savePicker(_ state: AppState, _ page: PickerPage, _ folder: URL, _ name: String, _ window: NSWindow) async
    {
        state.picker = page
        let place = PickerWindow.span(of: page, in: size, sidebar: state.sidebarVisible)
        let view = ZStack(alignment: .topLeading)
        {
            RootView().environmentObject(state)
            PickerCard(maxHeight: PickerWindow.room(in: size).height, keys: ModelMenuKeys())
                .environmentObject(state)
                .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                .frame(width: place.width)
                .padding(.top, PickerWindow.TOP)
                .padding(.leading, place.left)
        }
        let host = NSHostingView(rootView: AnyView(view))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        await save(host, folder, name, window: window)
        state.picker = nil
    }

    static func panel<Panel: View>(_ state: AppState, _ panel: Panel) -> NSHostingView<AnyView>
    {
        let corner = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let view = ZStack(alignment: .top)
        {
            RootView().environmentObject(state)
            panel
                .environmentObject(state)
                .clipShape(corner)
                .overlay(corner.strokeBorder(Theme.lineStrong, lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
                .padding(.top, Theme.BAR_HEIGHT + Theme.SPACE.s)
        }
        let host = NSHostingView(rootView: AnyView(view))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: size)
        return host
    }

    //Scroll bars flash up when a list appears, which would change the pictures
    static func hideScrollBars(in view: NSView)
    {
        if let scroller = view as? NSScrollView
        {
            scroller.hasVerticalScroller = false
            scroller.hasHorizontalScroller = false
        }
        for child in view.subviews { hideScrollBars(in: child) }
    }

    static func save<Content: View>(_ host: NSHostingView<Content>, _ folder: URL, _ name: String, window: NSWindow? = nil) async
    {
        if let window { window.contentView = host }
        host.window?.setContentSize(size)
        host.frame = NSRect(origin: .zero, size: size)
        await pause(0.8)
        host.layoutSubtreeIfNeeded()
        hideScrollBars(in: host)
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else
        {
            print("FAIL  \(name): no bitmap")
            return
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
        let file = folder.appendingPathComponent("\(name).png")
        try? data.write(to: file)
        print("saved \(file.lastPathComponent)  \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
    }
}

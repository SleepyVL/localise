import SwiftUI
import AppKit
import Combine

@main
enum Main
{
    //Held while the app runs, so a second copy cannot use the same data folder
    static var lock: CopyLock?

    //If the old data folder cannot be moved, say why and quit instead of opening empty
    private static func takeOver(_ former: URL, quietly: Bool)
    {
        let problem: String
        switch DataMove.takeOver(from: former, to: AppInfo.dataFolder)
        {
        case .nothingToDo, .moved: return
        case .oldCopyRunning: problem = "Quit \(AppInfo.formerName), then open \(AppInfo.name) again. It will take over your chats, settings and models."
        case .failed(let reason): problem = "Your chats, settings and models are still in \(former.path), but \(AppInfo.name) could not take the folder over. \(reason)"
        }
        if quietly { print(problem) }
        else
        {
            let alert = NSAlert()
            alert.messageText = "\(AppInfo.name) is the new name of \(AppInfo.formerName)"
            alert.informativeText = problem
            alert.addButton(withTitle: "Quit")
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate()
            alert.runModal()
        }
        exit(2)
    }

    static func main()
    {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--snapshot"), index + 1 < arguments.count
        {
            //Makes its own data folder, so it needs no lock
            Snapshot.run(folder: URL(fileURLWithPath: arguments[index + 1]))
            return
        }

        if let index = arguments.firstIndex(of: "--gallery"), index + 1 < arguments.count
        {
            Gallery.run(folder: URL(fileURLWithPath: arguments[index + 1]))
            return
        }

        if let index = arguments.firstIndex(of: UpdateFinish.ARGUMENT)
        {
            UpdateFinish.run(Array(arguments[(index + 1)...])) //The old copy, waiting to see the new one start
            return
        }

        let selfTest = arguments.firstIndex(of: "--self-test")
        if let former = AppInfo.formerDataFolder { takeOver(former, quietly: selfTest != nil) }
        switch CopyLock.take()
        {
        case .taken(let taken):
            lock = taken
        case .heldBy(let processID):
            if selfTest != nil
            {
                print("Another copy of \(AppInfo.name) is using \(AppInfo.dataFolder.path). Quit it first, or set LOCALISE_HOME to another folder.")
                exit(2)
            }
            WindowKeeper.bringForward(processID: processID)
            return
        case .unavailable:
            break //The data folder cannot be written to. The app still opens and says so
        }

        if let index = selfTest
        {
            let rest = Array(arguments[(index + 1)...])
            if rest.first == "window"
            {
                //Needs the real window, so the app starts as normal first
                WindowTest.requested = rest.dropFirst().filter { $0 != "--front" }
                if !rest.contains("--front") { TestInBackground.start() }
                LocaliseApp.main()
                return
            }
            Task
            { @MainActor in
                exit(await SelfTest.run(arguments: rest))
            }
            RunLoop.main.run()
            return
        }
        LocaliseApp.main()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate
{
    let state = AppState()
    private var signalSources: [DispatchSourceSignal] = []
    private var menuUpdates: AnyCancellable?

    private static func refreshModelMenu()
    {
        guard let menu = NSApp.mainMenu?.items.first(where: { $0.title == "Model" })?.submenu else { return }
        menu.delegate?.menuNeedsUpdate?(menu)
        menu.update()
    }

    func applicationDidFinishLaunching(_ notification: Notification)
    {
        NSWindow.allowsAutomaticWindowTabbing = false
        WindowKeeper.shared.listenForSecondCopy()
        AppLook.apply(alwaysDark: state.settings.forceDark)
        WindowKeeper.shared.watch(state.live)
        PickerWindow.shared.watch(state)
        //SwiftUI only updates menus when one opens, so shortcuts would use the old state without this
        menuUpdates = Publishers.MergeMany(state.$loadState.map { _ in }.eraseToAnyPublisher(), state.$isGenerating.map { _ in }.eraseToAnyPublisher(),
                                           state.$selectedModelID.map { _ in }.eraseToAnyPublisher(), state.$settings.map { _ in }.eraseToAnyPublisher())
            .debounce(for: .milliseconds(50), scheduler: DispatchQueue.main)
            .sink { MainActor.assumeIsolated { AppDelegate.refreshModelMenu() } }
        //macOS can start the app with no window at all, so open one
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3)
        {
            MainActor.assumeIsolated { WindowKeeper.shared.openIfMissing() }
        }
        if WindowTest.requested == nil
        {
            state.watchForUpdates()
            //By now this version works, so the one before it can go
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { UpdateInstall.tidy(app: Bundle.main.bundleURL.realLocation) }
        }
        if let arguments = WindowTest.requested
        {
            Task
            { @MainActor in
                let result = await WindowTest.run(state: state, arguments: arguments)
                WindowKeeper.shared.saveNow()
                state.shutDown()
                exit(result)
            }
        }

        //Otherwise kill and Ctrl-C leave the engine running with the model in memory
        for number in [SIGTERM, SIGINT]
        {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler
            { [weak self] in
                MainActor.assumeIsolated
                {
                    WindowKeeper.shared.saveNow()
                    self?.state.shutDown()
                    exit(0)
                }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification)
    {
        WindowKeeper.shared.saveNow()
        for window in NSApp.windows { window.orderOut(nil) } //Closing the engine takes a moment and would look frozen
        state.shutDown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool
    {
        WindowTest.requested == nil
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool
    {
        if !flag { WindowKeeper.shared.openIfMissing() }
        return true
    }
}

struct LocaliseApp: App
{
    static let MIN_WIDTH: CGFloat = 860
    static let MIN_HEIGHT: CGFloat = 540
    static let DEFAULT_WIDTH: CGFloat = 1280
    static let DEFAULT_HEIGHT: CGFloat = 820
    static let WINDOW_ID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene
    {
        Window(AppInfo.name, id: LocaliseApp.WINDOW_ID)
        {
            //The title bar's height is not part of the content
            RootView()
                .environmentObject(delegate.state)
                //Without a maximum size SwiftUI measures the whole window for every piece of a reply
                .frame(minWidth: LocaliseApp.MIN_WIDTH, maxWidth: .infinity, minHeight: LocaliseApp.MIN_HEIGHT - WindowKeeper.TITLE_BAR, maxHeight: .infinity)
                .ignoresSafeArea(.all, edges: .top)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: LocaliseApp.DEFAULT_WIDTH, height: LocaliseApp.DEFAULT_HEIGHT)
        .restorationBehavior(.disabled) //WindowKeeper does this instead
        .commands
        {
            AppCommands(state: delegate.state)
        }
    }
}

struct AppCommands: Commands
{
    @ObservedObject var state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands
    {
        //The menus exist without a window, so the opener is handed over here
        let _ = WindowKeeper.shared.setOpener { openWindow(id: LocaliseApp.WINDOW_ID) }
        CommandGroup(after: .appInfo)
        {
            Button("Check for Updates…") { Task { await state.checkFromMenu() } }
        }
        CommandGroup(replacing: .appSettings)
        {
            Button("Settings…") { state.screen = .settings }
                .keyboardShortcut(",", modifiers: .command)
        }
        CommandGroup(replacing: .newItem)
        {
            Button("New Chat")
            {
                state.screen = .chat
                state.newConversation()
            }
            .keyboardShortcut("n", modifiers: .command)
        }
        CommandGroup(after: .pasteboard)
        {
            Divider()
            Button("Find")
            {
                if !state.find() { NSSound.beep() }
            }
            .keyboardShortcut("f", modifiers: .command)
        }
        CommandGroup(replacing: .sidebar)
        {
            ViewMenuItems(state: state)
        }
        CommandMenu("Model")
        {
            ModelMenuItems(state: state)
        }
        CommandMenu("Preset")
        {
            PresetMenuItems(state: state)
        }
        CommandGroup(replacing: .help)
        {
            Button("Show Data Folder") { NSWorkspace.shared.open(AppInfo.dataFolder) }
            Button("Show Crash Reports") { NSWorkspace.shared.open(AppCommands.crashReports) }
        }
    }

    static var crashReports: URL
    {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    }
}

//Separate views, so the menu items redraw when the state changes
struct ViewMenuItems: View
{
    @ObservedObject var state: AppState

    var body: some View
    {
        ForEach(Screen.allCases.filter { $0 != .settings })
        { screen in
            Button(screen.rawValue) { state.screen = screen }
                .keyboardShortcut(KeyEquivalent(screen.shortcutKey), modifiers: .command)
        }
        Divider()
        Button(state.sidebarVisible ? "Hide Sidebar" : "Show Sidebar") { state.togglePanel(.sidebar) }
            .keyboardShortcut("s", modifiers: [.command, .control])
        Button(state.inspectorVisible ? "Hide Chat Settings" : "Show Chat Settings") { state.togglePanel(.inspector) }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(state.screen != .chat)
        Divider()
    }
}

struct ModelMenuItems: View
{
    @ObservedObject var state: AppState

    private var openTitle: String
    {
        if state.loadedModel != nil { return "Reopen Model" }
        return state.modelToLoad.map { "Open \(state.name(of: $0))" } ?? "Open Model"
    }

    var body: some View
    {
        Button("Choose Model…") { state.togglePicker() }
            .keyboardShortcut("l", modifiers: .command)
        Button("Model Settings…") { state.openLoadSettings() }
            .keyboardShortcut("l", modifiers: [.command, .option])
            .disabled(state.loadedModel == nil && state.selectedModel == nil)
        Divider()
        Button(openTitle) { state.loadSelectedModel() }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(state.engine == nil || state.isLoading || state.modelToLoad == nil || state.loadedModel != nil && !state.needsReload)
        Button(state.isLoading ? "Cancel Opening" : "Close Model") { state.unload() }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(state.loadedModel == nil && !state.isLoading)
        Divider()
        Button("Stop Generating") { state.stopGenerating() }
            .keyboardShortcut(".", modifiers: .command)
            .disabled(!state.isGenerating)
    }
}

struct PresetMenuItems: View
{
    @ObservedObject var state: AppState

    var body: some View
    {
        Button("Choose Preset…") { state.openPresetMenu() }
            .keyboardShortcut("p", modifiers: [.command, .option])
        Divider()
        Button("Save as New Preset…")
        {
            state.showPresetPanel()
            state.presetDialog = .save(name: "")
        }
        Button("Update Preset") { state.updatePreset() }
            .disabled(state.currentPreset == nil || state.presetStanding?.changed != true)
        Button("Import Presets…") { state.choosePresetFiles() }
    }
}

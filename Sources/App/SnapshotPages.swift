import SwiftUI
import AppKit

//Drawn taller than the window, so the whole page is in the picture

@MainActor
extension Snapshot
{
    private static let PAGE = NSSize(width: LocaliseApp.DEFAULT_WIDTH - Theme.SIDEBAR_WIDTH, height: 900)
    private static let SMALLEST_PAGE = NSSize(width: LocaliseApp.MIN_WIDTH - Theme.SIDEBAR_WIDTH, height: 900)

    static func takePages(folder: URL) async
    {
        defer { size = FULL }
        await takeSetUpPages(folder: folder)
        await takeNewPages(folder: folder)
        await takeIntelPicks(folder: folder)
    }

    private static func page<Content: View>(_ state: AppState, _ folder: URL, _ name: String, tall: CGFloat = 900, looks: Bool = true,
                                            @ViewBuilder _ content: () -> Content) async
    {
        for (suffix, width, appearance) in [("", PAGE.width, NSAppearance.Name.darkAqua), ("-light", PAGE.width, .aqua), ("-smallest", SMALLEST_PAGE.width, .darkAqua)]
        {
            if !looks && suffix == "-light" { continue }
            size = NSSize(width: width, height: tall)
            let window = OffscreenWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: -4000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            let host = NSHostingView(rootView: AnyView(content().frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.window).environmentObject(state)))
            host.sizingOptions = []
            window.contentView = host
            window.orderBack(nil)
            await save(host, folder, "page-\(name)\(suffix)")
            window.orderOut(nil)
        }
    }

    private static func sample(_ home: String, build: (URL) -> Void) -> AppState
    {
        let home = workFolder.appendingPathComponent(home, isDirectory: true)
        build(home)
        use(home: home)
        let state = AppState()
        state.ramBytes = SnapshotFixture.RAM_BYTES
        state.memorySpeed = SnapshotFixture.SPEED
        state.engines = [SnapshotFixture.engine]
        state.engine = SnapshotFixture.engine
        return state
    }

    private static func takeSetUpPages(folder: URL) async
    {
        let state = sample("home") { SnapshotFixture.build(home: $0, now: Date()) }
        for (index, used) in state.models.enumerated().dropLast()
        {
            state.settings.modelUse[used.id] = ModelUse(lastLoaded: Date().addingTimeInterval(-86_400 * 4 * Double(index)), seconds: 12, way: nil)
        }
        if let model = state.models.first(where: { $0.fileName.contains("Compass-3B") }), let estimate = state.estimate(for: model)
        {
            state.selectedModelID = model.id
            state.loadState = .loaded(LoadedModel(modelID: model.id, displayName: model.displayName, contextLength: estimate.contextLength, estimate: estimate,
                                                  host: "127.0.0.1", port: 52000, loadSeconds: 6.4, supportsTools: true, engineID: SnapshotFixture.engine.id))
            state.engineLog = SnapshotFixture.ENGINE_LOG
            state.engineMemoryBytes = estimate.totalBytes
        }
        state.searchResults = SnapshotFixture.searchResults
        state.repoFilesFor = SnapshotFixture.FILES_REPO
        state.repoFiles = SnapshotFixture.repoFiles
        await settle { state.mcpStates.count == 3 && !state.mcpStates.contains { $0.status == .starting } }

        await page(state, folder, "find") { DiscoverScreen() }
        state.importedModel = state.models.first?.url
        await page(state, folder, "find-added", looks: false) { DiscoverScreen() }
        state.importedModel = nil
        DiscoverScreen.opensOn = .results
        await page(state, folder, "find-results", looks: false) { DiscoverScreen() }
        DiscoverScreen.opensOn = .files
        await page(state, folder, "find-files") { DiscoverScreen() }
        state.repoInfo = HFRepoInfo(id: SnapshotFixture.FILES_REPO, gated: true)
        await page(state, folder, "find-gated", looks: false) { DiscoverScreen() }
        (state.repoExtras, state.repoInfo) = (SnapshotFixture.repoExtras, SnapshotFixture.visionInfo)
        await page(state, folder, "find-pictures", looks: false) { DiscoverScreen() }
        DiscoverScreen.opensOn = .picks

        await page(state, folder, "models") { ModelsScreen() }
        await page(state, folder, "tools", tall: 1500) { ToolsScreen() }
        await page(state, folder, "skills") { SkillsScreen() }
        await page(state, folder, "settings", tall: 1500) { SettingsScreen() }
        await page(state, folder, "developer", tall: 1200) { DeveloperScreen() }

        ToolsScreen.opensOn = .adding
        await page(state, folder, "tools-add", looks: false) { ToolsScreen() }
        ToolsScreen.opensOn = .file
        await page(state, folder, "tools-file", looks: false) { ToolsScreen() }
        ToolsScreen.opensOn = .list
        SkillsScreen.opensOn = .skill
        await page(state, folder, "skills-one") { SkillsScreen() }
        SkillsScreen.opensOn = .creating
        await page(state, folder, "skills-new", looks: false) { SkillsScreen() }
        SkillsScreen.opensOn = .list
        state.toolSettings.files = FileSettings(on: true, folders: [NSHomeDirectory() + "/Desktop", NSHomeDirectory() + "/Documents"])
        state.toolSettings.alwaysAllowed = [AllowedTool(server: "notes", tool: "read_note", serverPrint: "", toolPrint: "")]
        (state.settings.serverExposed, state.settings.serverOnNetwork) = (true, true)
        await page(state, folder, "models-open", tall: 1500) { ModelsScreen().environment(\.foldsOpen, true) }
        await page(state, folder, "tools-open", tall: 1500) { ToolsScreen().environment(\.foldsOpen, true) }
        await page(state, folder, "settings-open", tall: 1700) { SettingsScreen().environment(\.foldsOpen, true) }
        state.shutDown()
    }

    private static func takeNewPages(folder: URL) async
    {
        let state = sample("first-run") { SnapshotFixture.buildEmpty(home: $0) }
        await page(state, folder, "first-find") { DiscoverScreen() }
        await page(state, folder, "first-models", looks: false) { ModelsScreen() }
        await page(state, folder, "first-tools", looks: false) { ToolsScreen() }
        await page(state, folder, "first-skills", looks: false) { SkillsScreen() }

        let choices = state.picks
        if choices.count == 3, let set = downloadSet(state, choices[0].pick)
        {
            //Nothing really downloads
            let running = DownloadItem(set: set)
            (running.state, running.totalBytes, running.receivedBytes, running.bytesPerSecond) = (.downloading, Int64(choices[0].pick.bytes), Int64(choices[0].pick.bytes / 5 * 2), 24_000_000)
            let refused = DownloadItem(refused: "There is not enough room on the disk. This file needs 5.7 GB and 3.1 GB is free.", repo: choices[1].pick.repo,
                                       fileID: choices[1].pick.file, name: choices[1].pick.name)
            state.downloads = [running, refused]
            await page(state, folder, "first-downloading") { DiscoverScreen() }
            state.downloads = []
        }
        state.shutDown()
    }

    private static func takeIntelPicks(folder: URL) async
    {
        let state = sample("intel-picks") { SnapshotFixture.buildEmpty(home: $0) }
        let engines = SnapshotFixture.layeredEngines(home: workFolder.appendingPathComponent("intel-picks", isDirectory: true))
        guard engines.count == 2 else { return print("SKIP  the cards of the Intel Mac: this build carries no engines for it") }
        (state.engines, state.engine) = (engines, engines[0])
        await page(state, folder, "find-intel") { DiscoverScreen() }
        state.shutDown()
    }

    private static func downloadSet(_ state: AppState, _ pick: ModelPick) -> DownloadSet?
    {
        let name = (pick.file as NSString).lastPathComponent, folder = (pick.file as NSString).deletingLastPathComponent
        let part = HFFile(path: pick.file, size: pick.bytes, sha256: String(repeating: "0", count: 64))
        return state.library.downloadSet(repo: pick.repo, file: HFModelFile(name: name, quantisation: "Q4_K_M", parts: [part], folder: folder))
    }
}

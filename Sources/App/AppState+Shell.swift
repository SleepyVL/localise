import AppKit
import UniformTypeIdentifiers
import SwiftUI

@MainActor
extension AppState
{
    var panels: PanelLayout
    {
        PanelLayout(wantsSidebar: showChatList, wantsInspector: settings.showInspector, besideChat: screen == .chat, narrow: narrowWindow, narrowOpen: narrowPanel)
    }

    var sidebarVisible: Bool { panels.shows(.sidebar) }
    var inspectorVisible: Bool { panels.shows(.inspector) }

    func togglePanel(_ panel: SidePanel, animated: Bool = false)
    {
        var layout = panels
        layout.toggle(panel)
        if animated { withAnimation(Theme.PANEL) { apply(layout) } }
        else { apply(layout) }
        if picker != nil { PickerWindow.shared.place() } //The model bar has moved
    }

    func setNarrow(_ narrow: Bool)
    {
        var layout = panels
        layout.setNarrow(narrow)
        apply(layout)
    }

    private func apply(_ layout: PanelLayout)
    {
        if narrowWindow != layout.narrow { narrowWindow = layout.narrow }
        if narrowPanel != layout.narrowOpen { narrowPanel = layout.narrowOpen }
        if showChatList != layout.wantsSidebar { showChatList = layout.wantsSidebar }
        if settings.showInspector != layout.wantsInspector { settings.showInspector = layout.wantsInspector }
    }

    //On a separate card this is the card's memory, not the Mac's
    private var memoryHeld: (bytes: UInt64, onCard: Bool, estimated: Bool)?
    {
        guard let loaded = loadedModel, let use = memoryUse else { return nil }
        guard use.onCard else { return (use.bytes, false, use.estimated) }
        let measured = max(engineMemory.inUseBytes, engineReport.hostBytes)
        let beside = measured > 0 ? measured : loaded.estimate.ramBytes
        return beside > use.bytes ? (beside, false, measured == 0) : (use.bytes, true, use.estimated)
    }

    var memoryWords: String?
    {
        memoryHeld.map
        { held in
            held.onCard ? PlainWords.using(held.bytes, of: budgetInUse.cardBytes, about: held.estimated) + " on the card" : PlainWords.using(held.bytes, of: ramBytes, about: held.estimated)
        }
    }

    var memoryToFree: String? { memoryHeld.map { "Frees \($0.estimated ? "about " : "")\(PlainWords.memory($0.bytes))" } }

    //fromList: the arrow keys stay with the list, not the message box
    func showChat(_ id: UUID, fromList: Bool = false)
    {
        if fromList, screen != .chat { listKeepsKeys = true }
        if currentID != id { currentID = id }
        if screen != .chat { screen = .chat }
    }

    //False when there is nothing to find in
    func find() -> Bool
    {
        if picker != nil
        {
            if picker == .menu { picker = .list; return true }
            return WindowKeeper.shared.focusSearch()
        }
        if screen != .chat { return WindowKeeper.shared.focusSearch() }
        findChats()
        return true
    }

    func findChats()
    {
        if !sidebarVisible { togglePanel(.sidebar) }
        searchingChats = true
        Task
        { @MainActor in
            for _ in 0..<20 where searchingChats
            {
                if WindowKeeper.shared.focusSearch(inChats: true) { return }
                try? await Task.sleep(nanoseconds: 20_000_000) //The field is not drawn yet
            }
        }
    }

    func name(of model: LocalModel) -> String { modelNames[model.id] ?? model.readableName }
    func name(of loaded: LoadedModel) -> String { modelNames[loaded.modelID] ?? ModelNames.readable(loaded.displayName) }

    //The model that wrote the reply may be gone by now
    func name(ofFile name: String) -> String
    {
        models.first { $0.displayName == name }.map { self.name(of: $0) } ?? ModelNames.readable(name)
    }

    private var modelNames: [String: String]
    {
        let models = models + incompleteModels
        let ids = models.map(\.id)
        if shownNames.ids != ids { shownNames = (ids, ModelNames.readable(models)) }
        return shownNames.names
    }

    func chooseFiles(_ kind: FileChoice)
    {
        let chosen = FileChooser.ask(kind)
        if chosen.isEmpty { return }
        add(chosen.map { .file($0) })
    }
}

enum FileChoice: String
{
    case any, documents, pictures

    var title: String
    {
        switch self
        {
        case .any: return "Add documents or pictures"
        case .documents: return "Choose a document to ask about"
        case .pictures: return "Choose a picture to ask about"
        }
    }
}

//The window tests replace this
@MainActor
enum FileChooser
{
    static var ask: (FileChoice) -> [URL] = open

    private static func open(_ kind: FileChoice) -> [URL]
    {
        let panel = NSOpenPanel()
        panel.title = kind.title
        panel.message = kind.title
        panel.allowsMultipleSelection = true
        //Any file is allowed, and one that cannot be read says so
        if kind == .pictures { panel.allowedContentTypes = [.image] }
        return panel.runModal() == .OK ? panel.urls : []
    }
}

import SwiftUI
import AppKit

//An AppKit menu, because SwiftUI's cannot be opened by a shortcut

@MainActor
final class PresetMenu
{
    static let shared = PresetMenu()
    weak var anchor: NSView?
    private(set) var showing: NSMenu?

    var canOpen: Bool { anchor?.window != nil }

    private final class Item: NSMenuItem
    {
        var run: () -> Void = {}

        convenience init(_ title: String, on: Bool = false, enabled: Bool = true, run: @escaping () -> Void)
        {
            self.init(title: title, action: enabled ? #selector(chosen) : nil, keyEquivalent: "")
            self.run = run
            target = self
            state = on ? .on : .off
            isEnabled = enabled
        }

        //Runs after the menu has closed, because it may open a question over the window
        @objc private func chosen()
        {
            DispatchQueue.main.async { [run] in run() }
        }
    }

    func open(_ state: AppState)
    {
        guard let anchor, let window = anchor.window, window.attachedSheet == nil, showing == nil else { return }
        state.refreshPresets() //A file may have been copied in since
        anchor.scrollToVisible(anchor.bounds.insetBy(dx: 0, dy: -Theme.ROW))
        let menu = build(state)
        menu.minimumWidth = anchor.bounds.width
        showing = menu
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.isFlipped ? anchor.bounds.maxY + Theme.SPACE.xs : -Theme.SPACE.xs), in: anchor)
        showing = nil
    }

    func build(_ state: AppState) -> NSMenu
    {
        let menu = NSMenu(title: "Preset")
        menu.autoenablesItems = false
        let picked = state.current?.preset?.id
        let none = Item("None", on: picked == nil) { state.pickPreset(nil) }
        none.toolTip = "The settings this chat had before it was given a preset"
        menu.addItem(none)
        if !state.presets.isEmpty { menu.addItem(.separator()) }
        for preset in state.presets
        {
            let item = Item(title(preset, state), on: preset.id == picked) { state.pickPreset(preset) }
            item.toolTip = PresetWords.summary(preset.values)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(Item("Save as New…") { state.presetDialog = .save(name: "") })
        if let own = state.currentPreset
        {
            menu.addItem(Item("Update \(title(own, state))", enabled: state.presetStanding?.changed == true) { state.updatePreset() })
        }
        menu.addItem(.separator())
        menu.addItem(submenu("Rename", state) { preset in state.presetDialog = .rename(preset) })
        menu.addItem(submenu("Delete", state) { preset in state.presetDialog = .delete(preset) })
        menu.addItem(submenu("Export", state) { preset in state.exportPreset(preset) })
        menu.addItem(Item("Import…") { state.choosePresetFiles() })
        menu.addItem(Item("Show in Finder") { NSWorkspace.shared.open(state.presetStore.folder) })
        return menu
    }

    private func submenu(_ title: String, _ state: AppState, run: @escaping (Preset) -> Void) -> NSMenuItem
    {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        for preset in state.presets { menu.addItem(Item(self.title(preset, state) + "…") { run(preset) }) }
        item.submenu = menu
        item.isEnabled = !state.presets.isEmpty
        return item
    }

    //Two files can hold the same name, so the file is named too
    private func title(_ preset: Preset, _ state: AppState) -> String
    {
        let name = PresetWords.short(preset.name)
        let twins = state.presets.filter { $0.name.compare(preset.name, options: .caseInsensitive) == .orderedSame }.count
        return twins > 1 ? "\(name) (\(PresetWords.short(preset.file?.lastPathComponent ?? "")))" : name
    }
}

struct PresetAnchor: NSViewRepresentable
{
    func makeNSView(context: Context) -> NSView
    {
        let view = NSView()
        PresetMenu.shared.anchor = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context)
    {
    }
}

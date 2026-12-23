import SwiftUI
import AppKit

struct PresetSection: View
{
    @EnvironmentObject var state: AppState
    @State private var showingProblems = false

    var body: some View
    {
        let standing = state.presetStanding
        VStack(alignment: .leading, spacing: 0)
        {
            SectionHeader(title: "Preset", divided: false)
            {
                if standing?.changed == true { Badge(text: "Changed", colour: Theme.warn).padding(.vertical, -4).help("This chat no longer matches the preset") }
            }
            PresetButton(name: standing.map { PresetWords.short($0.name) }, changed: standing?.changed == true) { PresetMenu.shared.open(state) }
            VStack(alignment: .leading, spacing: Theme.SPACE.s)
            {
                if let standing { about(standing) }
                else if state.presets.isEmpty { line("A preset keeps instructions and the settings for replies under a name. Save the ones this chat uses from the list.") }
                if let unheeded = state.presetUnheeded { line(unheeded, Theme.warn) }
                if let reread = state.rereadNote { line(reread, Theme.secondary) }
                if !state.presetProblems.isEmpty { problems }
                if let notice = state.presetNotice
                {
                    HStack(alignment: .top, spacing: Theme.SPACE.s)
                    {
                        line(notice, Theme.secondary).textSelection(.enabled)
                        Spacer(minLength: 0)
                        IconButton(symbol: "xmark", help: "Dismiss") { state.presetNotice = nil }
                    }
                }
            }
            .padding(.top, Theme.SPACE.s)
            Hairline().padding(.top, Theme.SPACE.s)
        }
        //A file may be copied into the folder while another app is in front
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in state.refreshPresets() }
        .onAppear { state.refreshPresets() }
    }

    @ViewBuilder
    private func about(_ standing: PresetStanding) -> some View
    {
        let given = state.currentPreset?.values ?? state.current?.preset?.values ?? PresetValues()
        if !standing.onThisMac { line("This preset is not on this Mac. The chat keeps the settings it was given.") }
        else if standing.newer { line("The preset was changed after this chat was given it. The chat keeps what it has.") }
        line((standing.newer ? "It now s" : "S") + PresetWords.summary(given).dropFirst()).help(PresetWords.UNSET)
        ForEach(state.currentPreset?.notes ?? [], id: \.self) { line($0, Theme.warn) }
        if standing.edited || standing.newer || !standing.onThisMac
        {
            HStack(spacing: Theme.SPACE.l)
            {
                if standing.edited, standing.onThisMac
                {
                    link("Update", "Put this chat's settings into \(standing.name). Other chats keep what they were given.") { state.updatePreset() }
                }
                if standing.edited || !standing.onThisMac
                {
                    link("Save as new…", "Keep this chat's settings under a name") { state.presetDialog = .save(name: standing.onThisMac ? "" : standing.name) }
                }
                if standing.edited { link("Put back", "Go back to what the preset says") { state.putPresetBack() } }
                else if standing.newer { link("Use the new one", "Give this chat the preset as it is now") { state.pickPreset(state.currentPreset) } }
            }
        }
    }

    private var problems: some View
    {
        let count = state.presetProblems.count
        return Button(count == 1 ? "1 preset file cannot be used" : "\(count) preset files cannot be used") { showingProblems = true }
            .buttonStyle(BareButtonStyle(colour: Theme.warn))
            .font(Theme.caption)
            .popover(isPresented: $showingProblems, arrowEdge: .leading)
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.m)
                {
                    HuggingScroll(maxHeight: 200)
                    {
                        VStack(alignment: .leading, spacing: Theme.SPACE.m)
                        {
                            ForEach(state.presetProblems, id: \.self) { line($0, Theme.text).textSelection(.enabled) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Button("Show in Finder") { NSWorkspace.shared.open(state.presetStore.folder) }.buttonStyle(StandardButtonStyle(small: true))
                }
                .padding(Theme.SPACE.l)
                .frame(width: 300)
                .background(Theme.sidebar)
            }
    }

    private func line(_ text: String, _ colour: Color = Theme.tertiary) -> some View
    {
        Text(text).font(Theme.caption).foregroundStyle(colour).fixedSize(horizontal: false, vertical: true)
    }

    private func link(_ title: String, _ help: String, action: @escaping () -> Void) -> some View
    {
        Button(title, action: action).buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.caption).help(help)
    }
}

private struct PresetButton: View
{
    var name: String?
    var changed: Bool
    var action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        Button(action: action)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Text(name ?? "None").font(Theme.label).foregroundStyle(name == nil ? Theme.tertiary : Theme.text).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: Theme.ICON.small, weight: .medium)).foregroundStyle(Theme.tertiary)
            }
            .padding(.horizontal, Theme.SPACE.m)
            .frame(height: Theme.CONTROL)
            .background(hovering ? Theme.hover : Theme.raised, in: shape)
            .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
            .overlay(FocusRing(shown: focused))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .background(PresetAnchor())
        .help("Presets for this chat (Opt Cmd P)")
        .accessibilityLabel("Preset")
        .accessibilityValue((name ?? "None") + (changed ? ", changed" : ""))
        .accessibilityHint("Opens the list of presets")
    }
}

//Over the whole window, because the menu bar can ask when the panel is closed
struct PresetDialogs: ViewModifier
{
    @ObservedObject var state: AppState

    private var form: Binding<PresetDialog?>
    {
        Binding(get: { isForm ? state.presetDialog : nil }, set: { if $0 == nil, isForm { state.presetDialog = nil } })
    }

    private var question: Binding<Bool>
    {
        Binding(get: { state.presetDialog != nil && !isForm }, set: { if !$0, !isForm { state.presetDialog = nil } })
    }

    private var isForm: Bool
    {
        switch state.presetDialog
        {
        case .save, .rename: return true
        default: return false
        }
    }

    private var title: String
    {
        switch state.presetDialog
        {
        case .delete(let preset): return "Delete \(PresetWords.short(preset.name))?"
        default: return "Replace the changes in this chat?"
        }
    }

    func body(content: Content) -> some View
    {
        content
            .sheet(item: form) { PresetForm(dialog: $0).environmentObject(state) }
            .alert(title, isPresented: question, presenting: state.presetDialog)
            { dialog in
                switch dialog
                {
                case .delete(let preset): Button("Delete", role: .destructive) { state.deletePreset(preset) }
                case .replace(let preset): Button("Replace", role: .destructive) { state.pickPreset(preset, sure: true) }
                default: EmptyView()
                }
                Button("Cancel", role: .cancel) { }
            }
            message:
            { dialog in
                switch dialog
                {
                case .delete(let preset): Text(PresetWords.deleting(chats: state.chatsUsing(preset)))
                case .replace(let preset): Text("The settings of this chat were changed and no preset holds them. \(preset.map { PresetWords.short($0.name) } ?? "None") puts others in their place.")
                default: EmptyView()
                }
            }
    }
}

struct PresetForm: View
{
    @EnvironmentObject var state: AppState
    var dialog: PresetDialog
    @State private var name = ""
    @State private var refused: (name: String, reason: String)? //Shown until the name is changed
    @FocusState private var focused: Bool

    private var renaming: Preset?
    {
        if case .rename(let preset) = dialog { return preset }
        return nil
    }

    var body: some View
    {
        let problem = PresetStore.problem(with: name, among: state.presets, except: renaming?.id)
        let failure = refused.flatMap { $0.name == name ? $0.reason : nil }
        let blank = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            Text(renaming == nil ? "New preset" : "Rename preset").titleText().foregroundStyle(Theme.text)
            VStack(alignment: .leading, spacing: Theme.SPACE.s)
            {
                TextField("", text: $name, prompt: Text("Name").foregroundStyle(Theme.tertiary))
                    .textFieldStyle(.plain).font(Theme.label)
                    .focused($focused)
                    .fieldBox(focused: focused, invalid: failure != nil || problem != nil && !blank, height: Theme.CONTROL)
                    .accessibilityLabel("Name")
                    .onSubmit { save() }
                Text(failure ?? problem ?? " ").font(Theme.caption).foregroundStyle(failure == nil && blank ? Theme.tertiary : Theme.bad)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if renaming == nil
            {
                VStack(alignment: .leading, spacing: 0)
                {
                    SectionTitle(text: "What it holds").padding(.bottom, Theme.SPACE.xs)
                    ForEach(PresetWords.lines(state.valuesInUse), id: \.label)
                    { line in
                        KeyValueRow(label: line.label, value: line.value ?? "Not set", valueColour: line.value == nil ? Theme.tertiary : Theme.text)
                    }
                    Text("These are what this chat uses now. " + PresetWords.UNSET).font(Theme.caption).foregroundStyle(Theme.tertiary)
                        .fixedSize(horizontal: false, vertical: true).padding(.top, Theme.SPACE.m)
                }
            }
            HStack(spacing: Theme.SPACE.m)
            {
                Spacer()
                Button("Cancel") { state.presetDialog = nil }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
                Button(renaming == nil ? "Save" : "Rename") { save() }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
                    .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .background(Theme.sidebar)
        .onAppear
        {
            if case .save(let suggested) = dialog { name = suggested }
            else { name = renaming?.name ?? "" }
            focused = true
        }
    }

    private func save()
    {
        if PresetStore.problem(with: name, among: state.presets, except: renaming?.id) != nil { return }
        let problem: String?
        if let renaming { problem = state.renamePreset(renaming, to: name) }
        else { problem = state.savePreset(name: name) }
        refused = problem.map { (name, $0) }
        if problem == nil { state.presetDialog = nil }
    }
}

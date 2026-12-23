import SwiftUI

//The short menu under the model bar. The full list is in ModelPicker

//Gets every key before anything else, so they work as soon as the menu opens
@MainActor
final class ModelMenuKeys: ObservableObject
{
    @Published var lit: String?
    private(set) var moved = false //Lit by the keys and not by the pointer
    var order: [String] = []
    var choose: (String) -> Void = { _ in }
    var type: (String) -> Void = { _ in } //Typing a letter starts a search

    //Speaks through VoiceOver. The window tests replace it
    static var say: (String) -> Void =
    { words in
        guard let window = PickerWindow.shared.window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested,
                             userInfo: [.announcement: words, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func take(_ event: NSEvent) -> Bool
    {
        let held = event.modifierFlags.intersection([.command, .control, .option])
        switch event.keyCode
        {
        case 125 where held.isEmpty: move(1)
        case 126 where held.isEmpty: move(-1)
        case 36, 76:
            guard held.subtracting(.option).isEmpty, let lit else { return false }
            choose(lit)
        default:
            guard held.isEmpty, let text = event.characters, text.count == 1, let first = text.first, first.isLetter || first.isNumber else { return false }
            type(text)
        }
        return true
    }

    //A menu can open under a still pointer, and Return must not take the row that happens to be there
    private var resting: NSPoint?
    static var pointer: () -> NSPoint = { NSEvent.mouseLocation }

    func opened(at first: String)
    {
        resting = Self.pointer()
        lit = first
    }

    func point(at id: String)
    {
        guard resting != Self.pointer() else { return }
        resting = nil
        if lit != id { lit = id }
    }

    private func move(_ offset: Int)
    {
        moved = true
        lit = KeyList<String, EmptyView>.step(from: lit, in: order, by: offset)
        moved = false
    }
}

struct ModelMenu: View
{
    static let WIDTH: CGFloat = 440
    private static let SHOWN = 6 //Models, the rest are in the full list
    private static let AROUND: CGFloat = 190 //Height of what is under the models
    static let CLOSE = "close"
    static let FIND = "find"
    private static let (SETTINGS, ALL, ADD) = ("settings", "all", "add")

    @EnvironmentObject var state: AppState
    @ObservedObject var keys: ModelMenuKeys
    @Binding var filter: String
    var maxHeight: CGFloat

    //The loaded one first, then the last used
    private var models: [LocalModel]
    {
        let ordered = ModelPicking.ordered(state.models.filter { $0.canBeLoaded }, by: .recent, uses: state.settings.modelUse, lastID: state.settings.lastModelID)
        return Array((ordered.filter { $0.id == topID } + ordered.filter { $0.id != topID }).prefix(Self.SHOWN))
    }

    private var topID: String? { state.loadedModel?.modelID ?? state.loadingModel?.id }

    private var settingsID: String? { topID ?? state.selectedModelID }

    var body: some View
    {
        let models = models
        VStack(alignment: .leading, spacing: 0)
        {
            if models.isEmpty
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.xs)
                {
                    Text("No model yet").font(Theme.heading)
                    Text("A model is one large file that does the answering. Find one that suits this Mac, or add a file you have.")
                        .font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(Theme.CONTROL_INSET)
            }
            else
            {
                HuggingScroll(maxHeight: max(Theme.PAGE_ROW, maxHeight - Self.AROUND))
                {
                    VStack(spacing: 0) { ForEach(models) { row($0) } }
                }
            }
            Hairline().padding(.horizontal, Theme.SPACE.xs).padding(.vertical, Theme.SPACE.s)
            if topID != nil
            {
                MenuRow(id: Self.CLOSE, keys: keys, title: state.isLoading ? "Stop opening it" : "Close this model", note: state.isLoading ? nil : state.memoryToFree)
            }
            if settingsID != nil { MenuRow(id: Self.SETTINGS, keys: keys, title: "Settings for this model", note: "How it runs and what it needs") }
            if !state.models.isEmpty { MenuRow(id: Self.ALL, keys: keys, title: "All models", note: "\(state.models.count), with search and sizes") }
            MenuRow(id: Self.FIND, keys: keys, title: state.models.isEmpty ? "Find models" : "Find more models")
            if state.models.isEmpty { MenuRow(id: Self.ADD, keys: keys, title: "Add a file you have") }
        }
        .padding(Theme.PART_GAP)
        .onAppear { prepare(startingAt: models.first { $0.id != topID }?.id ?? models.first?.id ?? Self.FIND) }
        .onChange(of: state.models) { prepare() }
        .onChange(of: topID) { prepare() }
    }

    static func about(_ model: LocalModel, _ state: AppState) -> String
    {
        let abilities = ModelAbilities(model)
        return PlainWords.about(runs: state.outlook(for: model)?.verdict, seesPictures: abilities.vision == .ready, thinks: abilities.thinks,
                                size: ByteText.string(model.sizeBytes))
    }

    private func row(_ model: LocalModel) -> some View
    {
        let here = model.id == topID
        return MenuRow(id: model.id, keys: keys, title: state.name(of: model), tip: model.displayName,
                       detail: ModelMenu.about(model, state),
                       note: here ? (state.isLoading ? "Opening" : "In use") : (topID == nil ? "Open" : "Switch"),
                       noteColour: here ? (state.isLoading ? Theme.accent : Theme.good) : Theme.tertiary,
                       dot: here ? (state.isLoading ? Theme.accent : Theme.good) : nil, isModel: true)
    }

    private func prepare(startingAt first: String? = nil)
    {
        keys.order = models.map(\.id) + (topID != nil ? [Self.CLOSE] : []) + (settingsID != nil ? [Self.SETTINGS] : [])
            + (state.models.isEmpty ? [Self.FIND, Self.ADD] : [Self.ALL, Self.FIND])
        keys.choose = { choose($0) }
        keys.type = { filter = $0; state.picker = .list }
        if let first { keys.opened(at: first) }
        else if !keys.order.contains(keys.lit ?? "") { keys.lit = keys.order.first }
    }

    private func choose(_ id: String)
    {
        switch id
        {
        case Self.CLOSE:
            state.closePicker()
            state.unload()
        case Self.SETTINGS: settingsID.map { state.openLoadSettings($0) }
        case Self.ALL:
            filter = ""
            state.picker = .list
        case Self.FIND:
            state.closePicker()
            state.screen = .discover
        case Self.ADD:
            state.closePicker()
            state.screen = .models
        default:
            guard let model = state.models.first(where: { $0.id == id }) else { return }
            state.pick(model, byHand: ModelPicking.opensSettings(settingsFirst: state.settings.settingsFirst, option: NSEvent.modifierFlags.contains(.option)))
        }
    }
}

private struct MenuRow: View
{
    var id: String
    @ObservedObject var keys: ModelMenuKeys
    var title: String
    var tip = ""
    var detail: String? = nil
    var note: String? = nil
    var noteColour: Color = Theme.tertiary
    var dot: Color? = nil
    var isModel = false

    var body: some View
    {
        let lit = keys.lit == id
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        Button { keys.choose(id) }
        label:
        {
            HStack(spacing: Theme.CONTROL_INSET)
            {
                if isModel { StatusDot(colour: dot ?? Theme.tertiary, ring: dot == nil) }
                VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                {
                    Text(title).font(isModel ? Theme.heading : Theme.body).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                    if let detail { Text(detail).font(Theme.label).foregroundStyle(lit ? Theme.secondary : Theme.tertiary).lineLimit(1) }
                }
                Spacer(minLength: Theme.SPACE.m)
                if let note { Text(note).font(Theme.label).foregroundStyle(lit && noteColour == Theme.tertiary ? Theme.secondary : noteColour).lineLimit(1).fixedSize() }
            }
            .padding(.horizontal, Theme.CONTROL_INSET)
            .frame(height: isModel ? Theme.PAGE_ROW - Theme.SPACE.s : Theme.BUTTON + Theme.SPACE.xs)
            .background(lit ? Theme.hover : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focusable(false) //The arrow keys go through the rows
        .onContinuousHover { if case .active = $0 { keys.point(at: id) } }
        .help(tip)
        .accessibilityLabel(spoken)
        //Focus never moves to a row, so VoiceOver has to be told
        .onReceive(keys.$lit.dropFirst()) { if $0 == id, keys.moved { ModelMenuKeys.say(spoken) } }
        .accessibilityAddTraits(lit ? .isSelected : [])
    }

    private var spoken: String { [title, detail, note].compactMap { $0 }.joined(separator: ", ") }
}

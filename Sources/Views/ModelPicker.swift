import SwiftUI

//The full list of models and the page for one model's settings. The short menu is in ModelMenu

struct PickerCard: View
{
    static let WIDTH: CGFloat = 750
    static let TALLEST: CGFloat = 620

    @EnvironmentObject var state: AppState
    var maxHeight: CGFloat
    var keys: ModelMenuKeys
    //Kept here so Back finds the list as it was
    @State private var filter = ""
    @State private var highlighted: String?

    var body: some View
    {
        let menu = state.picker == .menu || state.picker == nil
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS_CARD, style: .continuous)
        Group
        {
            switch state.picker
            {
            case .settings(let id, let fromList):
                if let model = state.models.first(where: { $0.id == id })
                {
                    PickerSettings(model: model, fromList: fromList, maxHeight: maxHeight).id(id)
                }
                else { PickerList(filter: $filter, highlighted: $highlighted, maxHeight: maxHeight) } //Its file has been deleted
            case .list:
                PickerList(filter: $filter, highlighted: $highlighted, maxHeight: maxHeight)
            case .menu, nil:
                ModelMenu(keys: keys, filter: $filter, maxHeight: maxHeight)
            }
        }
        .frame(maxWidth: menu ? ModelMenu.WIDTH : .infinity)
        .background(menu ? Theme.raised : Theme.sidebar, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.lineStrong, lineWidth: 1))
        .foregroundStyle(Theme.text)
        .accentTint()
        .onExitCommand { state.closePicker() }
    }
}

struct PickerList: View
{
    @EnvironmentObject var state: AppState
    @Binding var filter: String
    @Binding var highlighted: String?
    var maxHeight: CGFloat
    @State private var optionHeld = false
    @FocusState private var typing: Bool

    private static let FIELD_HEIGHT: CGFloat = 46
    private static let AROUND: CGFloat = 122 //Height of everything around the list
    private static let LOADED_HEIGHT: CGFloat = 78
    private static let SORT_WIDTH: CGFloat = 130

    private struct Shown
    {
        var top: LocalModel? //Open or opening
        var models: [LocalModel]
        var blocked: [LocalModel] //Not complete, so they cannot be picked

        var order: [String] { (top.map { [$0.id] } ?? []) + models.map(\.id) }
        //The one used before the loaded one, so Cmd-L then Return goes back to it
        var first: String? { models.first?.id ?? top?.id }
    }

    private var shown: Shown
    {
        let topID = state.loadedModel?.modelID ?? state.loadingModel?.id
        let found = ModelPicking.ordered(ModelPicking.filtered(state.models, by: filter), by: state.settings.modelOrder,
                                         uses: state.settings.modelUse, lastID: state.settings.lastModelID)
        return Shown(top: found.first { $0.id == topID }, models: found.filter { $0.id != topID && $0.canBeLoaded },
                     blocked: found.filter { $0.id != topID && !$0.canBeLoaded })
    }

    private var hint: String
    {
        let byHand = ModelPicking.opensSettings(settingsFirst: state.settings.settingsBeforeOpening, option: optionHeld)
        if optionHeld { return byHand ? "Return shows its settings." : "Return opens it at once." }
        return byHand ? "Return shows its settings. With Option it opens at once." : "Return opens the model. With Option, its settings first."
    }

    var body: some View
    {
        let shown = shown
        ScrollViewReader
        { proxy in
            VStack(alignment: .leading, spacing: 0)
            {
                field(shown, proxy)
                Hairline()
                if let top = shown.top { loadedSection(top) }
                if state.models.isEmpty { nothing }
                else
                {
                    title
                    if shown.models.isEmpty && shown.blocked.isEmpty
                    {
                        Text(filter.isEmpty ? "No other models on this Mac." : "No models match.")
                            .font(Theme.label).foregroundStyle(Theme.tertiary)
                            .padding(.horizontal, 14).padding(.top, Theme.SPACE.xs).padding(.bottom, Theme.SPACE.l)
                    }
                    else
                    {
                        HuggingScroll(maxHeight: max(Theme.ROW_DOUBLE * 2, maxHeight - Self.AROUND - (shown.top == nil ? 0 : Self.LOADED_HEIGHT)))
                        {
                            VStack(spacing: 0)
                            {
                                ForEach(shown.models)
                                { model in
                                    PickerRow(model: model, selected: model.id == highlighted, pick: { pick(model.id) }, settings: { state.pick(model, byHand: true) }).id(model.id)
                                }
                                ForEach(shown.blocked) { PickerBlockedRow(model: $0) }
                            }
                            .padding(.bottom, Theme.SPACE.s)
                        }
                    }
                }
                Hairline()
                foot
            }
        }
        .onAppear
        {
            typing = true
            //Puts the cursor after the first letter, which was typed in the menu
            if !filter.isEmpty { DispatchQueue.main.async { (PickerWindow.shared.window?.firstResponder as? NSTextView)?.moveToEndOfDocument(nil) } }
            if highlighted == nil || !shown.order.contains(highlighted ?? "") { highlighted = shown.first }
        }
        .onChange(of: filter) { highlighted = self.shown.first }
        .onChange(of: state.models)
        {
            if !self.shown.order.contains(highlighted ?? "") { highlighted = self.shown.first } //The folder was read again
        }
        .onModifierKeysChanged(mask: .option, initial: true) { _, keys in optionHeld = keys.contains(.option) }
    }

    private func field(_ shown: Shown, _ proxy: ScrollViewProxy) -> some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            Image(systemName: "magnifyingglass").font(.system(size: Theme.ICON.bar, weight: .medium)).foregroundStyle(Theme.tertiary)
            TextField("", text: $filter, prompt: Text("Filter models").foregroundStyle(Theme.tertiary))
                .textFieldStyle(.plain)
                .font(Theme.title)
                .fontWeight(.regular)
                .focused($typing)
                .accessibilityLabel("Filter models")
                .accessibilityHint("Up and Down choose a model, Return opens it")
                .onKeyPress(.upArrow, phases: [.down, .repeat]) { _ in move(-1, shown, proxy) }
                .onKeyPress(.downArrow, phases: [.down, .repeat]) { _ in move(1, shown, proxy) }
                .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")], phases: .down) //Return, and Enter on the number pad
                { press in
                    guard let highlighted, press.modifiers.isSubset(of: [.option, .numericPad, .capsLock]) else { return .ignored }
                    pick(highlighted, option: press.modifiers.contains(.option))
                    return .handled
                }
            Text("Esc").font(Theme.caption).foregroundStyle(Theme.tertiary)
                .padding(.horizontal, Theme.SPACE.s).frame(height: Theme.BADGE)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.FIELD_HEIGHT)
        .contentShape(Rectangle())
        .onTapGesture { typing = true }
    }

    private func loadedSection(_ model: LocalModel) -> some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            ListGroupTitle(text: state.isLoading ? "Opening now" : "Open now")
            PickerLoadedRow(model: model, selected: model.id == highlighted, pick: { pick(model.id) })
            Hairline().padding(.top, Theme.SPACE.s)
        }
    }

    private var title: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            SectionTitle(text: "Your models")
            Picker("Sort by", selection: $state.settings.modelOrder)
            {
                ForEach(ModelOrder.allCases) { Text($0.label).tag($0) }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: Self.SORT_WIDTH)
            .help("The order of the list")
            .accessibilityLabel("Sort by")
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
    }

    private var nothing: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            Text("No models yet").font(Theme.heading)
            Text("Find one to download, or add a GGUF file you already have.").font(Theme.label).foregroundStyle(Theme.secondary)
        }
        .padding(14)
        .padding(.vertical, Theme.SPACE.m)
    }

    private var foot: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            if !state.models.isEmpty
            {
                Toggle("Choose settings first", isOn: $state.settings.settingsBeforeOpening)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(Theme.label)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize()
                    .help("Picking a model shows its settings before it opens. Hold Option to turn this round for one pick.")
                Text(hint).font(Theme.caption).foregroundStyle(optionHeld ? Theme.accent : Theme.tertiary)
            }
            Spacer(minLength: 0)
            Button("Find more models")
            {
                state.closePicker()
                state.screen = .discover
            }
            .buttonStyle(BareButtonStyle(colour: Theme.accent))
            .font(Theme.label)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
    }

    private func move(_ offset: Int, _ shown: Shown, _ proxy: ScrollViewProxy) -> KeyPress.Result
    {
        guard let next = KeyList<String, EmptyView>.step(from: highlighted, in: shown.order, by: offset) else { return .ignored }
        highlighted = next
        proxy.scrollTo(next)
        return .handled
    }

    private func pick(_ id: String, option: Bool? = nil)
    {
        guard let model = state.models.first(where: { $0.id == id }) else { return }
        state.choose(model, option: option ?? NSEvent.modifierFlags.contains(.option), fromList: true)
    }
}

//"northwind · 35B-A3B · qwen4moe"
private func about(_ model: LocalModel) -> String
{
    [model.publisher, model.sizeLabel, model.info?.architecture ?? ""].filter { !$0.isEmpty }.joined(separator: "  ·  ")
}

private struct PickerLoadedRow: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var selected: Bool
    var pick: () -> Void

    var body: some View
    {
        ListRow(selected: selected, height: Theme.ROW_DOUBLE, action: pick)
        {
            StatusDot(colour: state.isLoading ? Theme.accent : Theme.good, pulsing: state.isLoading)
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: Theme.SPACE.s)
                {
                    RowTitle(text: state.name(of: model), font: Theme.labelStrong, bright: true).help(model.displayName)
                    AbilityMarks(abilities: ModelAbilities(model))
                }
                if state.isLoading { LoadingFigure() } else { RowFigure(text: facts) }
            }
            Spacer(minLength: Theme.SPACE.m)
            buttons.hidden().allowsHitTesting(false).accessibilityHidden(true)
        }
        .overlay(alignment: .trailing) { buttons.padding(.trailing, Theme.SPACE.s + Theme.SPACE.m) }
    }

    private var buttons: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            IconButton(symbol: "slider.horizontal.3", help: "Settings for this model") { state.pick(model, byHand: true) }
            Button(state.isLoading ? "Cancel" : "Close") { state.unload() }
                .buttonStyle(StandardButtonStyle(small: true))
                .help(state.isLoading ? "Stop opening it" : "Close the model and free its memory")
        }
    }

    private var facts: String
    {
        var parts: [String] = []
        if let loaded = state.loadedModel { parts.append("Remembers \(Figures.count(loaded.contextLength)) tokens") }
        if let memory = state.memorySummary { parts.append(memory) }
        if state.needsReload { parts.append("settings changed") }
        return parts.joined(separator: "  ·  ")
    }
}

private struct PickerRow: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var selected: Bool
    var pick: () -> Void
    var settings: () -> Void
    @State private var hovering = false

    private static let QUANT_WIDTH: CGFloat = 78
    private static let SIZE_WIDTH: CGFloat = 62
    private static let FIT_WIDTH: CGFloat = 136

    var body: some View
    {
        ListRow(selected: selected, height: Theme.ROW_DOUBLE, action: pick)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: Theme.SPACE.s)
                {
                    RowTitle(text: state.name(of: model), font: Theme.labelStrong, bright: true).help(model.displayName)
                    AbilityMarks(abilities: ModelAbilities(model))
                }
                RowFigure(text: about(model), font: Theme.caption)
            }
            Spacer(minLength: Theme.SPACE.m)
            RowFigure(text: model.quantisation).frame(width: Self.QUANT_WIDTH, alignment: .leading)
            RowFigure(text: ByteText.string(model.sizeBytes)).frame(width: Self.SIZE_WIDTH, alignment: .trailing)
            Group
            {
                FitBadge(runs: state.outlook(for: model))
            }
            .padding(.leading, Theme.SPACE.s)
            .frame(width: Self.FIT_WIDTH, alignment: .leading)
            Color.clear.frame(width: Theme.CONTROL_SMALL, height: 1) //Room for the button drawn over the row
        }
        .overlay(alignment: .trailing)
        {
            IconButton(symbol: "slider.horizontal.3", help: "Choose settings, then open", action: settings)
                .opacity(selected || hovering ? 1 : 0)
                .padding(.trailing, Theme.SPACE.s + Theme.SPACE.m)
        }
        .onHover { hovering = $0 }
    }
}

private struct PickerBlockedRow: View
{
    var model: LocalModel

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                Text(model.readableName).font(Theme.labelStrong).foregroundStyle(Theme.tertiary).lineLimit(1).help(model.displayName)
                Text(about(model)).font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
            }
            Spacer(minLength: Theme.SPACE.m)
            FitBadge(fit: .unreadable, detail: model.info?.loadBlocker ?? "", word: "Incomplete")
        }
        .padding(.horizontal, 14)
        .frame(height: Theme.ROW_DOUBLE)
        .help(model.info?.loadBlocker ?? "This file is not complete.")
        .accessibilityElement(children: .combine)
    }
}

//"Reading weights · 8 of about 12 s"
struct LoadingFigure: View
{
    @EnvironmentObject var state: AppState
    var colour: Color = Theme.secondary

    var body: some View
    {
        if let started = state.loadStarted, case .loading(_, let progress) = state.loadState
        {
            TimelineView(.periodic(from: started, by: 1))
            { context in
                Text(ModelPicking.loadingWords(step: state.engineReport.phase.word, progress: progress,
                                               seconds: max(0, Int(context.date.timeIntervalSince(started))), expected: state.expectedSeconds))
                    .font(Theme.figure).foregroundStyle(colour).lineLimit(1)
            }
        }
        else { Text("Opening").font(Theme.figure).foregroundStyle(colour) }
    }
}

extension EngineLogReport.Phase
{
    var word: String
    {
        switch self
        {
        case .starting: return "Starting"
        case .opening: return "Opening"
        case .readingWeights: return "Reading weights"
        case .preparingContext: return "Setting up context"
        case .warmingUp: return "Warming up"
        case .ready: return "Ready"
        }
    }
}

//Changes are kept as they are made, so there is nothing to save
struct PickerSettings: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var fromList: Bool
    var maxHeight: CGFloat
    @State private var advanced = false

    private static let HEADER: CGFloat = 52
    private static let FOOT: CGFloat = 48
    private static let SUMS_WIDTH: CGFloat = 268

    private var isLoaded: Bool { state.loadedModel?.modelID == model.id }

    var body: some View
    {
        let room = max(200, maxHeight - Self.HEADER - Self.FOOT)
        VStack(spacing: 0)
        {
            header
            Hairline()
            HStack(alignment: .top, spacing: 0)
            {
                HuggingScroll(maxHeight: room) { choices.padding(Theme.SPACE.xl) }
                    .frame(maxWidth: .infinity)
                HuggingScroll(maxHeight: room)
                {
                    VStack(alignment: .leading, spacing: 0)
                    {
                        SectionHeader(title: "Memory", divided: false)
                        LoadMemory(model: model)
                    }
                    .padding(.horizontal, Theme.SPACE.xl)
                    .padding(.bottom, Theme.SPACE.xl)
                    .padding(.top, Theme.SPACE.s)
                }
                .frame(width: Self.SUMS_WIDTH)
            }
            .overlay(alignment: .trailing) { Hairline(vertical: true).padding(.trailing, Self.SUMS_WIDTH) }
            Hairline()
            foot
        }
    }

    private var header: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            if fromList { IconButton(symbol: "chevron.left", help: "Back to the list", size: .bar) { state.picker = .list } }
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: Theme.SPACE.s)
                {
                    Text(state.name(of: model)).font(Theme.heading).lineLimit(1).truncationMode(.middle).help(model.displayName)
                    AbilityMarks(abilities: ModelAbilities(model))
                }
                Text([about(model), model.quantisation, ByteText.string(model.sizeBytes)].joined(separator: "  ·  "))
                    .font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
            }
            Spacer(minLength: Theme.SPACE.m)
            if isLoaded { FitBadge(fit: .loaded, chip: true) }
        }
        .padding(.leading, fromList ? Theme.SPACE.m : Theme.SPACE.xl)
        .padding(.trailing, Theme.SPACE.xl)
        .frame(height: Self.HEADER)
        .accessibilityElement(children: .contain)
    }

    private var choices: some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            ContextSlider(model: model, startsFocused: true)
            RunChoice(model: model, divided: true)
            if model.pictureReader != nil { PicturesControl(model: model).padding(.top, Theme.SPACE.m) }
            DisclosureBlock(isOpen: $advanced)
            {
                Text("Advanced").font(Theme.label).foregroundStyle(Theme.secondary)
            }
            content:
            {
                LayersControl(model: model)
                ExpertPlacementControl(model: model)
                DraftingControl(model: model)
                FlashAttentionControl(model: model)
                LoadFacts(model: model)
            }
            .padding(.top, Theme.SPACE.l)
        }
    }

    private var foot: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            if state.modelSettings(model.id).hasLoadChoices
            {
                Button("Reset") { state.updateModelSettings(model.id) { $0 = $0.withoutLoadChoices } }
                    .buttonStyle(StandardButtonStyle())
                    .help("Put all of these settings back to automatic")
            }
            if isLoaded { Text("Kept for this model as you change them.").font(Theme.caption).foregroundStyle(Theme.tertiary) }
            else
            {
                Toggle("Show this before opening a model", isOn: $state.settings.settingsBeforeOpening)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(Theme.label)
                    .foregroundStyle(Theme.secondary)
                    .fixedSize()
                    .help("What you choose here is kept for this model. Switched off, a model opens as soon as you pick it.")
            }
            Spacer(minLength: 0)
            Button(isLoaded ? "Done" : "Cancel") { state.closePicker() }.buttonStyle(StandardButtonStyle())
            Button(isLoaded ? "Reopen" : "Open") { state.begin(model) }
                .buttonStyle(PrimaryButtonStyle())
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canBeLoaded || isLoaded && !state.needsReload)
                .help(isLoaded && !state.needsReload ? "Nothing has changed since it was opened" : "Open it with these settings (Cmd Return)")
        }
        .padding(.horizontal, Theme.SPACE.xl)
        .frame(height: Self.FOOT)
    }
}

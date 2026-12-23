import SwiftUI

struct TopBar: View
{
    static let PILL = RoundedRectangle(cornerRadius: 17, style: .circular) //Half its height. A Capsule leaves a stray line at each end of its border

    @EnvironmentObject var state: AppState
    @State private var fullScreen = false

    private static let LIGHTS_RESERVE: CGFloat = 88 //Room for the window's close, minimise and zoom buttons
    private static let SIDE_INSET: CGFloat = 12

    var body: some View
    {
        let folded = !state.sidebarVisible
        let running = folded ? state.downloads.filter { $0.state.isActive }.count : 0 //The sidebar shows these when it is open
        ZStack
        {
            HStack(spacing: Theme.SPACE.s)
            {
                if folded
                {
                    IconButton(symbol: "sidebar.left", help: "Show sidebar", size: .top) { state.togglePanel(.sidebar, animated: true) }
                        .padding(.leading, fullScreen ? 0 : TopBar.LIGHTS_RESERVE - TopBar.SIDE_INSET) //Full screen has no window buttons
                }
                Spacer()
                if running > 0
                {
                    let words = running == 1 ? "1 download in progress" : "\(running) downloads in progress"
                    Button { state.screen = .models }
                    label:
                    {
                        HStack(spacing: Theme.SPACE.xs)
                        {
                            Image(systemName: "arrow.down.circle").font(.system(size: Theme.ICON.bar))
                            Text("\(running)").font(Theme.figure)
                        }
                    }
                    .buttonStyle(BareButtonStyle(boxed: true))
                    .help(words)
                    .accessibilityLabel(words)
                }
                let here = state.screen == .chat
                IconButton(symbol: "slider.horizontal.3", help: state.inspectorVisible ? "Close chat settings" : "Chat settings", size: .top, on: state.inspectorVisible)
                {
                    state.togglePanel(.inspector, animated: true)
                }
                .opacity(here ? 1 : 0)
                .disabled(!here)
                .accessibilityHidden(!here)
            }
            .padding(.horizontal, TopBar.SIDE_INSET)

            //Both sides use the wider gap, so the bar stays in the middle
            ModelBar().padding(.horizontal, folded && !fullScreen ? TopBar.LIGHTS_RESERVE + Theme.BUTTON + Theme.SPACE.m : TopBar.SIDE_INSET + Theme.BUTTON + Theme.SPACE.m)
        }
        .frame(height: Theme.BAR_HEIGHT)
        .background(Theme.window)
        .onAppear { fullScreen = NSApp.windows.contains { $0.isVisible && $0.styleMask.contains(.fullScreen) } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in fullScreen = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in fullScreen = false }
    }
}

struct ModelBar: View
{
    @EnvironmentObject var state: AppState
    @State private var hovering = false
    @FocusState private var focused: Bool

    private static let HEIGHT: CGFloat = 34
    private static let WIDTH: CGFloat = 440
    private static let NARROWEST: CGFloat = 220
    private static let SIDE: CGFloat = 88 //The same on both sides, so the bar stays in the middle

    private enum Showing
    {
        case noModels
        case noneChosen
        case chosen(LocalModel)
        case wouldNotFit(LocalModel, LoadEstimate)
        case blocked(LocalModel, String) //The file is incomplete
        case loading(progress: Double)
        case loaded(LoadedModel, changed: Bool)
        case failed
    }

    private var showing: Showing
    {
        if case .loading(_, let progress) = state.loadState { return .loading(progress: progress) }
        if case .failed = state.loadState { return .failed }
        if let loaded = state.loadedModel { return .loaded(loaded, changed: state.needsReload) }
        guard let model = state.selectedModel else { return state.models.isEmpty ? .noModels : .noneChosen }
        if let blocker = model.info?.loadBlocker { return .blocked(model, blocker) }
        if let estimate = state.estimate(for: model), estimate.verdict == .tooBig { return .wouldNotFit(model, estimate) }
        return .chosen(model)
    }

    var body: some View
    {
        let showing = showing
        HStack(spacing: Theme.SPACE.m)
        {
            Color.clear.frame(width: Self.SIDE, height: 1)
            Button { state.togglePicker() }
            label:
            {
                HStack(spacing: Theme.PART_GAP)
                {
                    dot(showing)
                    //The words get shorter before the name is cut
                    ViewThatFits(in: .horizontal)
                    {
                        line(showing, short: false)
                        line(showing, short: true)
                        line(showing, short: true)
                    }
                    Image(systemName: "chevron.down").font(.system(size: Theme.ICON.small, weight: .semibold)).foregroundStyle(Theme.tertiary)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: Self.NARROWEST, idealWidth: Self.WIDTH, maxWidth: Self.WIDTH)
                .frame(height: Self.HEIGHT)
                .background { fill(showing) }
                .clipShape(TopBar.PILL)
                .overlay(TopBar.PILL.strokeBorder(border(showing), lineWidth: 1))
                .overlay(FocusRing(shown: focused, radius: Self.HEIGHT / 2, circular: true))
                .contentShape(TopBar.PILL)
            }
            .buttonStyle(.plain)
            .focused($focused)
            .focusEffectDisabled()
            .onHover { hovering = $0 }
            .help(tooltip(showing) + (file(showing).map { " Its file is \($0)." } ?? "") + " Click to change model (Cmd L).")
            .accessibilityLabel("Model")
            .accessibilityValue(tooltip(showing))
            .accessibilityHint("Opens the list of models")
            Color.clear.frame(width: Self.SIDE, height: Theme.CONTROL).overlay(alignment: .leading) { action(showing).fixedSize() }
        }
    }

    //Only filled part way when the engine has said how far it is
    @ViewBuilder
    private func fill(_ showing: Showing) -> some View
    {
        if case .loading(let progress) = showing
        {
            ZStack(alignment: .leading)
            {
                Theme.raised
                Theme.accent.opacity(0.12)
                if progress > 0
                {
                    GeometryReader { geometry in Theme.accent.opacity(0.22).frame(width: min(progress, 1) * geometry.size.width) }
                }
            }
        }
        else { hovering || state.picker != nil ? Theme.hover : Theme.raised }
    }

    private func border(_ showing: Showing) -> Color
    {
        switch showing
        {
        case .loading: return Theme.accent.opacity(0.6)
        case .failed: return Theme.bad.opacity(0.5)
        default: return Theme.lineStrong
        }
    }

    private func nameColour(_ showing: Showing) -> Color
    {
        switch showing
        {
        case .noModels, .noneChosen: return Theme.secondary
        default: return Theme.text
        }
    }

    @ViewBuilder
    private func dot(_ showing: Showing) -> some View
    {
        switch showing
        {
        case .noModels, .noneChosen, .chosen: StatusDot(colour: Theme.tertiary, ring: true)
        case .wouldNotFit, .blocked: StatusDot(colour: Theme.warn, ring: true)
        case .loading: StatusDot(colour: Theme.accent, pulsing: true)
        case .loaded(_, let changed): StatusDot(colour: changed ? Theme.warn : Theme.good)
        case .failed: StatusDot(colour: Theme.bad)
        }
    }

    private func name(_ showing: Showing) -> String
    {
        switch showing
        {
        case .noModels: return "No model yet"
        case .noneChosen: return "No model open"
        case .loaded(let loaded, _): return state.name(of: loaded)
        case .loading: return (state.loadingModel ?? state.selectedModel).map { state.name(of: $0) } ?? "Model"
        case .chosen(let model), .wouldNotFit(let model, _), .blocked(let model, _): return state.name(of: model)
        case .failed: return state.selectedModel.map { state.name(of: $0) } ?? "No model open"
        }
    }

    private func line(_ showing: Showing, short: Bool) -> some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            Text(name(showing)).font(Theme.heading).foregroundStyle(nameColour(showing)).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: Theme.SPACE.xs)
            words(showing, short: short)
        }
    }

    @ViewBuilder
    private func words(_ showing: Showing, short: Bool) -> some View
    {
        switch showing
        {
        case .noModels, .noneChosen: word("Pick one to begin")
        case .chosen: word("Not open")
        case .wouldNotFit: word(short ? "Too big" : "Too big as it is set", colour: Theme.warn)
        case .blocked: word("Not complete", colour: Theme.warn)
        case .loading: OpeningWords(short: short)
        case .loaded(_, let changed):
            if changed { word("Settings changed", colour: Theme.warn) }
            else { word("Ready" + (short ? "" : state.memoryWords.map { ", " + $0 } ?? "")) }
        case .failed: word("Did not open", colour: Theme.bad)
        }
    }

    private func word(_ text: String, colour: Color = Theme.secondary) -> some View
    {
        Text(text).font(Theme.label).foregroundStyle(colour).monospacedDigit().lineLimit(1).layoutPriority(1)
    }

    //The graphics card if that ran out, else normal memory
    private func shortfall(_ estimate: LoadEstimate) -> (bytes: UInt64, limit: UInt64)
    {
        let budget = estimate.budget(main: state.budget)
        if budget.unified { return (estimate.gpuBytes, budget.gpuBytes) }
        if !budget.processorOnly, estimate.gpuBytes > budget.gpuBytes { return (estimate.gpuBytes, budget.gpuBytes) }
        return (estimate.ramBytes, budget.ramLimitBytes)
    }

    private func file(_ showing: Showing) -> String?
    {
        switch showing
        {
        case .loaded(let loaded, _): return loaded.displayName
        case .chosen(let model), .wouldNotFit(let model, _), .blocked(let model, _): return model.displayName
        case .noModels, .noneChosen, .loading, .failed: return nil
        }
    }

    private func tooltip(_ showing: Showing) -> String
    {
        switch showing
        {
        case .noModels: return "No model yet. Find one to download, or add a file you have."
        case .noneChosen: return "No model is open."
        case .chosen(let model): return "\(state.name(of: model)) is not open."
        case .wouldNotFit(let model, let estimate):
            let need = shortfall(estimate)
            return "\(state.name(of: model)) needs \(Figures.bytes(need.bytes, of: need.limit)), so it will not fit as it is set."
        case .blocked(_, let blocker): return blocker
        case .loading: return "\(state.engineReport.phase.label)."
        case .loaded(let loaded, let changed):
            var text = "\(state.name(of: loaded)) is ready, and remembers \(Figures.count(loaded.contextLength)) tokens of the chat."
            if let summary = state.memorySummary { text += " It uses " + summary + "." }
            if let use = state.memoryUse, use.estimated { text += " The memory figure is the plan's until the engine reports its own." }
            if let placement = state.placementSummary { text += " " + placement + "." }
            if let engine = state.engineInUse { text += " Run by the engine \(engine.id)." }
            if changed { text += " Settings have changed: reopen it to use them." }
            return text
        case .failed: return "The model did not open."
        }
    }

    @ViewBuilder
    private func action(_ showing: Showing) -> some View
    {
        switch showing
        {
        case .noModels:
            if state.screen != .discover { Button("Find models") { state.screen = .discover }.buttonStyle(PrimaryButtonStyle()) }
        case .noneChosen:
            Button("Choose") { state.openPicker() }.buttonStyle(PrimaryButtonStyle()).help("Choose a model to open (Cmd L)")
        case .chosen:
            Button("Open") { state.chooseSelectedModel() }.buttonStyle(PrimaryButtonStyle()).help("Open this model (Cmd R opens it at once)")
        case .wouldNotFit:
            Button("Open") { state.chooseSelectedModel() }.buttonStyle(StandardButtonStyle()).help("Shows what will not fit first")
        case .blocked:
            EmptyView()
        case .loading:
            Button("Cancel") { state.unload() }.buttonStyle(StandardButtonStyle()).help("Stop opening it (Cmd E)")
        case .loaded(_, let changed):
            if changed
            {
                Button("Reopen") { state.loadSelectedModel() }.buttonStyle(PrimaryButtonStyle()).help("Open it again with the settings as they are now (Cmd R)")
            }
        case .failed:
            Button("Try again") { state.loadSelectedModel() }.buttonStyle(StandardButtonStyle()).help("Try to open it again (Cmd R)")
        }
    }
}

//"Opening, 8 of about 12 s"
private struct OpeningWords: View
{
    @EnvironmentObject var state: AppState
    var short: Bool

    var body: some View
    {
        if let started = state.loadStarted, case .loading(_, let progress) = state.loadState
        {
            TimelineView(.periodic(from: started, by: 1))
            { context in
                words(PlainWords.opening(progress: progress, seconds: max(0, Int(context.date.timeIntervalSince(started))), expected: short ? nil : state.expectedSeconds))
            }
        }
        else { words("Opening") }
    }

    private func words(_ text: String) -> some View
    {
        Text(text).font(Theme.label).foregroundStyle(Theme.text).monospacedDigit().lineLimit(1).fixedSize()
    }
}

import SwiftUI

//One control per load setting, shared by the settings panel and the model picker. Changes are saved at once

struct LoadMemory: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let estimate = state.estimate(for: model)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.m)
            {
                if let blocker = model.info?.loadBlocker
                {
                    //The file cannot be loaded, so the sums below are not a promise
                    FitBadge(fit: .unreadable, unified: state.budget.unified, chip: true)
                    Text(blocker).font(Theme.caption).foregroundStyle(Theme.bad).fixedSize(horizontal: false, vertical: true)
                }
                else { FitBadge(runs: state.outlook(for: model), chip: true) }
                MemoryBreakdown(estimate: estimate, budget: estimate.budget(main: state.budget))
                if model.info?.loadBlocker == nil, let note = state.crowdedNote(for: model, estimate: estimate)
                {
                    Text(note).font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(estimate.notesBesideChoice, id: \.self)
                { note in
                    Text(note).font(Theme.caption)
                        .foregroundStyle(estimate.verdict == .fitsOnGPU || estimate.fitsByDesign ? Theme.secondary : Theme.colour(for: estimate.verdict))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct ContextSlider: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var startsFocused = false
    @State private var typed = ""
    @FocusState private var focused: Bool

    private static let FIELD_WIDTH: CGFloat = 84

    var body: some View
    {
        if let info = model.info, let estimate = state.estimate(for: model), let auto = state.automaticPlan(for: model)
        {
            let limit = max(info.contextLength, FitCalculator.MINIMUM_CONTEXT)
            let steps = ContextChoice.steps(upTo: limit)
            let saved = state.modelSettings(model.id).contextLength
            VStack(alignment: .leading, spacing: Theme.SPACE.xs)
            {
                Text("How much of the chat it remembers (context length)").font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                KeyValueRow(label: "Tokens")
                {
                    TextField("", text: $typed)
                        .textFieldStyle(.plain)
                        .font(Theme.figure)
                        .multilineTextAlignment(.trailing)
                        .focused($focused)
                        .frame(width: ContextSlider.FIELD_WIDTH)
                        .fieldBox(focused: focused, height: Theme.CONTROL_SMALL)
                        .accessibilityLabel("How much of the chat it remembers, in tokens")
                        .onSubmit { settle(limit) }
                    AutoSwitch(isOn: Binding(get: { saved == nil }, set: { choose($0 ? nil : estimate.contextLength) }))
                }
                if steps.count > 1
                {
                    Slider(value: Binding(
                        get: { ContextChoice.position(of: estimate.contextLength, in: steps) },
                        set: { place in
                            let step = steps[min(max(Int(place.rounded()), 0), steps.count - 1)]
                            if step != estimate.contextLength { choose(step) }
                        }), in: 0...Double(steps.count - 1))
                        .controlSize(.small)
                        .accessibilityLabel("How much of the chat it remembers")
                        .accessibilityValue("\(Figures.count(estimate.contextLength)) tokens")
                }
                Text("More takes more memory and longer to read. This model goes up to \(Figures.count(limit)) tokens. Auto uses \(Figures.count(auto.contextLength)).")
                    .font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true)
            }
            .onAppear
            {
                typed = Figures.count(estimate.contextLength)
                if startsFocused { focused = true }
            }
            //Counts while typing, so Load does not need Return first
            .onChange(of: typed)
            {
                guard focused, let value = ContextChoice.parse(typed), value == ContextChoice.clamped(value, limit: limit), value != estimate.contextLength else { return }
                choose(value)
            }
            .onChange(of: focused) { if !focused { settle(limit) } }
            .onChange(of: estimate.contextLength)
            {
                if !focused || ContextChoice.parse(typed) != estimate.contextLength && saved == nil { typed = Figures.count(estimate.contextLength) }
            }
        }
    }

    private func choose(_ value: Int?)
    {
        state.updateModelSettings(model.id) { $0.contextLength = value }
        if !focused, let value { typed = Figures.count(value) }
    }

    //Out of range becomes the nearest length, nonsense goes back to what it was
    private func settle(_ limit: Int)
    {
        let shown = state.estimate(for: model)?.contextLength ?? limit
        if let value = ContextChoice.parse(typed).map({ ContextChoice.clamped($0, limit: limit) })
        {
            if value != shown { state.updateModelSettings(model.id) { $0.contextLength = value } }
            typed = Figures.count(value)
        }
        else { typed = Figures.count(shown) }
    }
}

struct AutoSwitch: View
{
    @Binding var isOn: Bool

    var body: some View
    {
        Toggle("Auto", isOn: $isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .font(Theme.caption)
            .tint(Theme.accent)
            .fixedSize()
    }
}

struct LayersControl: View
{
    enum Choice: Hashable
    {
        case auto
        case all
        case none
        case custom
    }

    @EnvironmentObject var state: AppState
    var model: LocalModel
    @State private var custom = false //Keeps the slider open even at all or none

    var body: some View
    {
        if let estimate = state.estimate(for: model), let auto = state.automaticPlan(for: model)
        {
            let saved = state.modelSettings(model.id).gpuLayers
            let choice = choice(saved, total: estimate.totalLayers)
            KeyValueRow(label: "Graphics card layers")
            {
                Picker("Graphics card layers", selection: Binding(
                    get: { choice },
                    set: { choose($0, auto: auto.gpuLayers, total: estimate.totalLayers, current: saved) }))
                {
                    Text("Auto (\(auto.gpuLayers) of \(estimate.totalLayers))").tag(Choice.auto)
                    Text("All").tag(Choice.all)
                    Text("None").tag(Choice.none)
                    Text("Custom").tag(Choice.custom)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: LoadSettings.PICKER_WIDTH)
            }
            .help(auto.strategy == .processorPreferred && auto.figureSource.isEmpty
                  ? "How many of the model's \(estimate.totalLayers) layers run on the graphics card. An expert model that shares its work with a card like this one tends to stall, so Auto puts none there."
                  : auto.strategy == .processorPreferred
                  ? "How many of the model's \(estimate.totalLayers) layers run on the graphics card. For this kind of model the processor alone was measured as faster than sharing with the card, so Auto puts none there."
                  : "How many of the model's \(estimate.totalLayers) layers run on the graphics card. The rest run on the processor, which is slower.")
            if choice == .custom
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    Slider(value: Binding(
                        get: { Double(saved ?? auto.gpuLayers) },
                        set: { value in state.updateModelSettings(model.id) { $0.gpuLayers = Int(value.rounded()) } }),
                           in: 0...Double(max(estimate.totalLayers, 1)), step: 1)
                        .controlSize(.mini)
                        .accessibilityLabel("Graphics card layers")
                    Text("\(saved ?? auto.gpuLayers) of \(estimate.totalLayers)").font(Theme.figure).foregroundStyle(Theme.text)
                }
                .frame(height: Theme.CONTROL)
            }
        }
    }

    private func choice(_ saved: Int?, total: Int) -> Choice
    {
        guard let saved else { return .auto }
        if custom { return .custom }
        if saved >= total { return .all }
        return saved <= 0 ? .none : .custom
    }

    private func choose(_ choice: Choice, auto: Int, total: Int, current: Int?)
    {
        custom = choice == .custom
        state.updateModelSettings(model.id)
        { settings in
            switch choice
            {
            case .auto: settings.gpuLayers = nil
            case .all: settings.gpuLayers = total
            case .none: settings.gpuLayers = 0
            case .custom: settings.gpuLayers = current ?? auto
            }
        }
    }
}

struct FlashAttentionControl: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let engine = state.plannedEngine(for: model)
        {
            if engine.locksFlashAttention
            {
                Text("Flash attention is set by the engine on this Mac.")
                    .font(Theme.caption).foregroundStyle(Theme.tertiary).frame(height: Theme.CONTROL)
            }
            else
            {
                KeyValueRow(label: "Flash attention")
                {
                    Toggle("Flash attention", isOn: Binding(
                        get: { state.modelSettings(model.id).flashAttention ?? engine.flashAttentionDefault },
                        set: { value in state.updateModelSettings(model.id) { $0.flashAttention = value == engine.flashAttentionDefault ? nil : value } }))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            }
        }
    }
}

struct LoadFacts: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let estimate = state.estimate(for: model)
        {
            if let engine = estimate.companion?.engine ?? state.engine
            {
                KeyValueRow(label: "Engine", value: engine.label).help("This model would be run by the engine \(engine.id)")
                if engine.usesGraphicsCard, !estimate.strategy.nothingOnCard
                {
                    KeyValueRow(label: "Layers on the graphics card", value: "\(estimate.gpuLayers) of \(estimate.totalLayers)")
                }
            }
            if estimate.strategy == .expertsInMemory
            {
                KeyValueRow(label: "Expert weights in memory", value: "\(estimate.cpuExpertLayers) of \(estimate.expertLayers) layers")
            }
            if let threads = state.plannedThreads(for: model)
            {
                KeyValueRow(label: "Processor threads", value: "\(threads)")
            }
        }
    }
}

//Only for a model with experts on a Mac with a separate card
struct ExpertPlacementControl: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let info = model.info, info.isMixtureOfExperts, !state.budget.unified, !state.budget.processorOnly
        {
            let saved = state.modelSettings(model.id).cpuExpertLayers
            let estimate = state.estimate(for: model)
            let planned = estimate?.cpuExpertLayers ?? 0
            let unused = saved == nil && estimate?.strategy.nothingOnCard == true
            let blocks = max(info.blockCount, 1)
            VStack(alignment: .leading, spacing: Theme.SPACE.xs)
            {
                KeyValueRow(label: "Experts in memory", height: Theme.CONTROL)
                {
                    Text(unused ? "Not used" : (estimate?.strategy == .tiered ? "Shared" : label(planned, of: blocks))).font(Theme.figure).foregroundStyle(unused ? Theme.tertiary : Theme.text)
                    Toggle("Auto", isOn: Binding(
                        get: { saved == nil },
                        set: { isAuto in state.updateModelSettings(model.id) { $0.cpuExpertLayers = isAuto ? nil : (unused ? blocks : planned) } }))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(Theme.caption)
                        .tint(Theme.accent)
                }
                if saved != nil
                {
                    Slider(value: Binding(
                        get: { Double(saved ?? planned) },
                        set: { value in state.updateModelSettings(model.id) { $0.cpuExpertLayers = Int(value.rounded()) } }),
                           in: 0...Double(blocks), step: 1)
                        .controlSize(.small)
                        .tint(Theme.accent)
                }
                if !state.engineCapabilities.supportsExpertPlacement
                {
                    Text("This engine cannot keep expert weights in normal memory.")
                        .font(Theme.caption).foregroundStyle(Theme.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
            .help(unused ? "Nothing is on the graphics card for this model, so there is nothing to place. Switch Auto off to put its layers on the card and keep the experts in memory. " + FitCalculator.cardWarning(info, state.budget)
                         : "This model has \(info.expertCount) experts in each layer and uses \(info.expertUsedCount) for each token. Keeping them in normal memory leaves the graphics card for the layers every token goes through.")
        }
    }

    private func label(_ layers: Int, of blocks: Int) -> String
    {
        if layers <= 0 { return "None" }
        if layers >= blocks { return "All \(blocks)" }
        return "\(layers) of \(blocks)"
    }
}

//A load setting, so a change needs a reload
struct DraftingControl: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        let drafting = state.drafting(for: model)
        if drafting != .notOffered
        {
            KeyValueRow(label: "Drafting", height: Theme.CONTROL)
            {
                Text(DraftingControl.text(drafting)).font(Theme.caption)
                    .foregroundStyle(drafting == .on ? Theme.text : Theme.tertiary)
                    .lineLimit(1)
                Toggle("Drafting", isOn: Binding(
                    get: { drafting == .on },
                    set: { on in state.updateModelSettings(model.id) { $0.drafting = on ? nil : false } }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Theme.accent)
                    .disabled(drafting == .engineLacksIt || drafting == .refused || drafting == .notStarted)
            }
            .help("This model carries a small block that guesses the next few tokens, which the model then checks in one go. Where it was measured with this engine it wrote faster. The wording of a reply can differ a little from one written without it. A change applies the next time the model loads.")
        }
    }

    static func text(_ drafting: DraftingState) -> String
    {
        switch drafting
        {
        case .on: return "On, built into this model"
        case .off: return "Off"
        case .engineLacksIt: return "Not in this engine"
        case .refused: return "Off, it does not work with this file"
        case .notStarted: return "Off, the engine could not start it"
        case .notOffered: return ""
        }
    }
}

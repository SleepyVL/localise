import SwiftUI

//Ways to share a mixture-of-experts model between the graphics card and the processor. The speeds come from the engine's settings file
struct RunChoice: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var divided = false

    var body: some View
    {
        let layouts = state.layouts(for: model)
        if !layouts.isEmpty, let info = model.info
        {
            let saved = state.modelSettings(model.id)
            let usual = FitCalculator.defaultLayout(for: info, budget: state.budget)
            let byHand = saved.gpuLayers != nil || saved.cpuExpertLayers != nil
            let chosen = byHand ? nil : layouts.first { $0.id == saved.layering }
            VStack(alignment: .leading, spacing: 0)
            {
                SectionHeader(title: "How it runs", divided: divided)
                VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                {
                    RunChoiceRow(name: "Automatic", detail: usual.map { "Localise chooses. For this model that is: \($0.name)" } ?? "Localise chooses",
                                 selected: !byHand && chosen == nil) { choose(nil) }
                    ForEach(layouts)
                    { layout in
                        RunChoiceRow(name: layout.name, detail: [layout.plainLine, layout.speedLine].filter { !$0.isEmpty }.joined(separator: " "), tag: layout.standing,
                                     selected: chosen?.id == layout.id) { choose(layout.id) }
                    }
                }
                .padding(.horizontal, -Theme.SPACE.s) //Lines up the text with the rest, not the fill
                .accessibilityElement(children: .contain)
                .accessibilityLabel("How it runs")
                let sentence = byHand ? "The layers or the experts are set by hand below. Choose one of these to go back to it."
                                      : (chosen ?? usual)?.sentence ?? ""
                if !sentence.isEmpty
                {
                    Text(sentence)
                        .font(Theme.caption)
                        .foregroundStyle(Theme.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, Theme.SPACE.s)
                }
                WithheldNote(info: info, budget: state.budget).padding(.top, Theme.SPACE.s)
            }
            .help(help(info))
        }
        else if let info = model.info, !FitCalculator.withheld(for: info, budget: state.budget).isEmpty
        {
            //Nothing to choose, so say why
            VStack(alignment: .leading, spacing: 0)
            {
                SectionHeader(title: "How it runs", divided: divided)
                WithheldNote(info: info, budget: state.budget)
            }
        }
    }

    private func help(_ info: GGUFInfo) -> String
    {
        let source = state.budget.tuning[info.architecture]?.source ?? ""
        return "The speeds were measured on \(state.memorySpeed.isMeasured ? "this kind of Mac" : "a similar Mac")\(source.isEmpty ? "" : " with \(source)"). A bigger model is slower. A change takes effect when the model is opened again."
    }

    private func choose(_ id: String?)
    {
        state.updateModelSettings(model.id) { $0.chooseLayering(id) }
    }
}

struct WithheldNote: View
{
    var info: GGUFInfo
    var budget: MemoryBudget

    var body: some View
    {
        if let missing = FitCalculator.withheld(for: info, budget: budget).first
        {
            Text("Not offered: \(missing.reason).")
                .font(Theme.caption)
                .foregroundStyle(Theme.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct RunChoiceRow: View
{
    var name: String
    var detail: String
    var tag = ""
    var selected: Bool
    var action: () -> Void
    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        Button(action: action)
        {
            HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.m)
            {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: Theme.ICON.row))
                    .foregroundStyle(selected ? Theme.accent : Theme.tertiary)
                VStack(alignment: .leading, spacing: 1)
                {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.s)
                    {
                        Text(name).font(Theme.labelStrong).foregroundStyle(Theme.text)
                        if !tag.isEmpty { Text(tag).font(Theme.caption).foregroundStyle(Theme.tertiary) }
                    }
                    if !detail.isEmpty
                    {
                        Text(detail).font(Theme.caption).foregroundStyle(Theme.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.SPACE.s)
            .padding(.vertical, Theme.SPACE.xs)
            .background(selected ? Theme.selected : (hovering ? Theme.hover : .clear), in: shape)
            .overlay(FocusRing(shown: focused))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .focused($focused)
        .focusEffectDisabled() //The row draws its own ring
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([name, tag, detail].filter { !$0.isEmpty }.joined(separator: ". "))
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { action() }
    }
}

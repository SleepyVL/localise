import SwiftUI

//Cancel is the safe choice here, so nothing uses the accent colour
struct LoadWarningSheet: View
{
    @EnvironmentObject var state: AppState
    @State private var asked: LoadState? //The answer changes the state before the sheet has gone

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.warn)
                Text(title).font(Theme.title).kerning(Theme.TITLE_KERNING)
            }
            if let short = question?.short
            {
                Text(short.words(name: name)).font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                Text(MemoryShortage.ADVICE).font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            else if let estimate = question?.estimate
            {
                ForEach(estimate.notes, id: \.self)
                { note in
                    Text(note).font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
                }
                MemoryBreakdown(estimate: estimate, budget: estimate.budget(main: state.budget))
                Text(advice(estimate))
                    .font(Theme.label).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.SPACE.m)
            {
                Spacer()
                Button("Open anyway") { state.confirmLoad() }.buttonStyle(StandardButtonStyle(colour: Theme.warn))
                Button("Cancel") { state.declineLoad() }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Theme.sidebar)
        .onAppear { asked = state.loadState }
    }

    private var question: (modelID: String, estimate: LoadEstimate, short: MemoryShortage?)?
    {
        for shown in [state.loadState, asked]
        {
            if case .needsConfirmation(let id, let estimate, let short)? = shown { return (id, estimate, short) }
        }
        return nil
    }

    private var model: LocalModel? { question.flatMap { asked in state.models.first { $0.id == asked.modelID } } }

    private var name: String { model.map { state.name(of: $0) } ?? "This model" }

    private var title: String
    {
        if question?.short != nil { return MemoryShortage.TITLE }
        guard let model else { return RunVerdict.tooBig.words }
        return (state.outlook(for: model)?.verdict ?? .tooBig).words
    }

    private func advice(_ estimate: LoadEstimate) -> String
    {
        let budget = estimate.budget(main: state.budget)
        guard !budget.unified, estimate.gpuBytes > budget.gpuBytes else { return estimate.advice }
        return "Opening it anyway asks the graphics card for more than it has. Nothing fails when that happens, but replies can slow to less than a word a second. " + estimate.advice
    }
}

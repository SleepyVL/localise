import SwiftUI

//Cancel is the safe choice here, so nothing uses the accent colour
struct LoadWarningSheet: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.warn)
                Text("This is too big for this Mac as it is set").font(Theme.title).kerning(Theme.TITLE_KERNING)
            }
            if case .needsConfirmation(_, let estimate) = state.loadState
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
    }

    private func advice(_ estimate: LoadEstimate) -> String
    {
        let budget = estimate.budget(main: state.budget)
        if budget.processorOnly || budget.unified
        {
            return "Let it remember less of the chat (a smaller context length), or get a smaller file of the same model."
        }
        if estimate.gpuBytes > budget.gpuBytes
        {
            return "Opening it anyway asks the graphics card for more than it has. Nothing fails when that happens, but replies can slow to less than a word a second. Letting it remember less of the chat, so that all of it stays on the card, is several times faster than moving part of it to the processor."
        }
        return "Let it remember less of the chat (a smaller context length), or get a smaller file of the same model."
    }
}

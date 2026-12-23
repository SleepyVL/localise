import SwiftUI

//What the open model is using. Shown on the Engine and log page
struct EngineNow: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if state.loadedModel != nil
        {
            VStack(alignment: .leading, spacing: 0)
            {
                if let memory = state.memorySummary { DetailRow("Memory in use", memory) }
                if let placement = state.placementSummary { DetailRow("Layers", placement) }
                HStack(spacing: Theme.SPACE.l)
                {
                    Text("Speed").font(Theme.label).foregroundStyle(Theme.tertiary).frame(width: DetailRow.LABEL, alignment: .leading)
                    LiveSpeed(figures: state.live.figures)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 3)
            }
        }
    }
}

//Its own view, so a new sample only redraws this
private struct LiveSpeed: View
{
    @ObservedObject var figures: LiveFigures

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            PulseTrace(samples: figures.speedSamples)
            Text(figures.speedSamples.last.map { "\(Int($0.rounded())) a second" } ?? "Idle").font(Theme.label).monospacedDigit().foregroundStyle(Theme.secondary)
        }
        .help("Pieces of text a second, while a reply is written")
    }
}

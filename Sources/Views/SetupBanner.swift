import SwiftUI
import AppKit

//Tells a new user what to do next. Goes away once there is an engine and a model

struct SetupBanner: View
{
    @EnvironmentObject var state: AppState

    private var step: SetupStep
    {
        let downloading = state.downloads.contains { $0.state != .finished && $0.state != .cancelled }
        return SetupStep.next(engines: state.engines, arch: EngineCatalogue.currentArch, hasEngine: state.engine != nil,
                              modelCount: state.models.count, downloading: downloading)
    }

    var body: some View
    {
        switch step
        {
        case .needsEngine(let reason):
            NoticeStrip(text: "Localise needs an engine, the program that runs models. " + reason, colour: Theme.warn, symbol: "exclamationmark.triangle.fill")
            {
                Button("Show the folder for it") { NSWorkspace.shared.open(AppInfo.enginesFolder) }.buttonStyle(StandardButtonStyle(small: true))
                Button("Look again") { state.refreshEngines() }.buttonStyle(StandardButtonStyle(small: true))
            }
            .help(reason + " Put an engine folder in the Engines folder, then look again.")
        case .needsModel:
            //Find models already says this
            if state.screen != .discover
            {
                NoticeStrip(text: "You need a model before you can chat. Pick one that suits this Mac, or add a file you already have.",
                            colour: Theme.accent, symbol: "arrow.down.circle.fill")
                {
                    Button("Pick a model") { state.screen = .discover }.buttonStyle(StandardButtonStyle(small: true))
                }
            }
        case .ready:
            EmptyView()
        }
    }
}

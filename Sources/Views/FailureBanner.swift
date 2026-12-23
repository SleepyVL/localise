import SwiftUI

//Shown when a model did not open or the engine stopped
struct FailureBanner: View
{
    @EnvironmentObject var state: AppState
    var reason: String
    @State private var open = false

    var body: some View
    {
        let log = state.lastFailure?.log ?? ""
        VStack(spacing: 0)
        {
            NoticeStrip(text: firstLine)
            {
                if state.lastFailure?.offersAutomatic == true
                {
                    Button("Go back to Automatic") { state.returnToAutomaticLayering() }
                        .buttonStyle(StandardButtonStyle(small: true))
                        .help("Runs this model the Automatic way and opens it again. The chat is kept.")
                }
                Button(open ? "Less" : "More") { open.toggle() }
                    .buttonStyle(StandardButtonStyle(small: true))
                    .help("The whole reason and the engine's last lines")
                Button("Show log") { state.screen = .developer }.buttonStyle(StandardButtonStyle(small: true)).help("What the engine printed, all of it")
                Button("Dismiss") { state.loadState = .unloaded }.buttonStyle(StandardButtonStyle(small: true))
            }
            if open
            {
                HStack(alignment: .top, spacing: Theme.SPACE.m)
                {
                    HuggingScroll(maxHeight: 96)
                    {
                        Text(log.isEmpty ? reason : reason + "\n\n" + log)
                            .font(Theme.figure)
                            .foregroundStyle(Theme.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    IconButton(symbol: "doc.on.doc", help: "Copy the reason and the engine's last lines")
                    {
                        Clipboard.copy(log.isEmpty ? reason : reason + "\n\n" + log)
                    }
                }
                .padding(.horizontal, Theme.SPACE.l)
                .padding(.vertical, Theme.SPACE.m)
                .background(Theme.sidebar)
                .overlay(alignment: .bottom) { Hairline() }
            }
        }
    }

    private var firstLine: String
    {
        let line = reason.split(separator: "\n").first.map(String.init) ?? reason
        if let name = state.lastFailure?.modelName, !name.isEmpty { return "\(state.name(ofFile: name)) is not open. \(line)" }
        return line
    }
}

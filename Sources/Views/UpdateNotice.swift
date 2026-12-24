import SwiftUI

//The small box at the bottom of the sidebar

struct UpdateCard: View
{
    @EnvironmentObject var state: AppState
    var news: UpdateNews

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.s)
            {
                Text(news.title).font(Theme.labelStrong).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if news.download == nil || state.updateStage != .preparing
                {
                    IconButton(symbol: "xmark", help: news.download == nil ? "Close" : "Not now. Settings still has it") { state.putAway(news) }
                }
            }
            if news.download != nil, let stage = state.updateStageWords
            {
                words(stage)
                if case .downloading(let fraction) = state.updateStage { ProgressLine(fraction: fraction) }
                if state.updateStage == .preparing { BusyLine() }
            }
            else if state.fetchedVersion == news.version, news.download != nil
            {
                words(UpdateSheet.steps)
            }
            else
            {
                ForEach(Array(news.lines.enumerated()), id: \.offset) { words($0.element) }
            }
            HStack(spacing: Theme.SPACE.m)
            {
                if news.hasMore, state.updateStage == nil || news.download == nil { Button("See more") { state.shownNews = news }.buttonStyle(StandardButtonStyle(small: true)) }
                if news.download != nil { UpdateButtons(news: news) }
            }
            .padding(.top, Theme.SPACE.xxs)
        }
        .padding(Theme.CONTROL_INSET)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS_LARGE, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS_LARGE, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
        .padding(Sidebar.SIDE)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(news.title)
    }

    private func words(_ text: String) -> some View
    {
        Text(text).font(Theme.caption).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

//What can be done about a newer version at this moment
struct UpdateButtons: View
{
    @EnvironmentObject var state: AppState
    var news: UpdateNews

    var body: some View
    {
        switch state.updateStage
        {
        case .none:
            if state.canUpdate(to: news) { button("Update") { state.startUpdate(news) } }
            else { button("Download") { state.download(news) } }
        case .downloading: button("Stop", Theme.text) { state.stopUpdate() }
        case .ready: button(state.busyWith == nil ? "Restart now" : "Restart when \(state.busyWith ?? "")") { state.restartIntoUpdate(news) }
        case .preparing: EmptyView()
        case .waiting: button("Do not restart", Theme.text) { state.stopUpdate() }
        case .failed:
            button("Try again", Theme.text) { state.startUpdate(news) }
            button("Download") { state.download(news) }
        }
    }

    private func button(_ title: String, _ colour: Color = Theme.accent, _ action: @escaping () -> Void) -> some View
    {
        Button(title, action: action).buttonStyle(StandardButtonStyle(colour: colour, small: true))
    }
}

//The same with the sidebar hidden
struct UpdateStrip: View
{
    @EnvironmentObject var state: AppState
    var news: UpdateNews

    var body: some View
    {
        let stage = news.download == nil ? nil : state.updateStageWords
        NoticeStrip(text: stage ?? news.title + ".", colour: Theme.accent, symbol: "sparkles")
        {
            if stage == nil { Button("What's new") { state.shownNews = news }.buttonStyle(StandardButtonStyle(small: true)) }
            else { UpdateButtons(news: news) }
            if stage == nil || state.updateStage?.underWay == false { putAway }
        }
    }

    private var putAway: some View
    {
        Button(news.download == nil ? "Close" : "Not now") { state.putAway(news) }.buttonStyle(StandardButtonStyle(small: true))
    }
}

struct UpdateSheet: View
{
    static var steps: String
    {
        "When it has downloaded, open the file, quit \(AppInfo.name) and drag the new one onto Applications."
            + (AppState.updateRules == nil ? " macOS will ask you to allow it again." : "")
    }

    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    var news: UpdateNews

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            Text(news.download == nil ? "What's new in \(AppInfo.name) \(news.version.text)" : news.title).titleText().foregroundStyle(Theme.text)
            HuggingScroll(maxHeight: 340)
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.l)
                {
                    ForEach(news.parts, id: \.version)
                    { part in
                        if news.parts.count > 1 { Text("Version \(part.version.text)").font(Theme.heading).foregroundStyle(Theme.text) }
                        if part.notes.isEmpty { Text("Nothing was written about this one.").font(Theme.body).foregroundStyle(Theme.secondary) }
                        else { MarkdownView(text: part.notes) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if news.download != nil, !state.canUpdate(to: news) { Text(Self.steps).font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: Theme.SPACE.m)
            {
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
                if news.download != nil, state.updateStage == nil
                {
                    Button(state.canUpdate(to: news) ? "Update" : "Download")
                    {
                        if state.canUpdate(to: news) { state.startUpdate(news) }
                        else { state.download(news) }
                        dismiss()
                    }
                    .buttonStyle(PrimaryButtonStyle())
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(Theme.sidebar)
    }
}

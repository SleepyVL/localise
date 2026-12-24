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
                IconButton(symbol: "xmark", help: news.download == nil ? "Close" : "Not now. Settings still has it") { state.putAway(news) }
            }
            if state.fetchedVersion == news.version, news.download != nil
            {
                words(UpdateSheet.STEPS)
            }
            else
            {
                ForEach(Array(news.lines.enumerated()), id: \.offset) { words($0.element) }
            }
            HStack(spacing: Theme.SPACE.m)
            {
                if news.hasMore { Button("See more") { state.shownNews = news }.buttonStyle(StandardButtonStyle(small: true)) }
                if news.download != nil { Button("Download") { state.download(news) }.buttonStyle(StandardButtonStyle(colour: Theme.accent, small: true)) }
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

//The same with the sidebar hidden
struct UpdateStrip: View
{
    @EnvironmentObject var state: AppState
    var news: UpdateNews

    var body: some View
    {
        NoticeStrip(text: news.title + ".", colour: Theme.accent, symbol: "sparkles")
        {
            Button("What's new") { state.shownNews = news }.buttonStyle(StandardButtonStyle(small: true))
            Button(news.download == nil ? "Close" : "Not now") { state.putAway(news) }.buttonStyle(StandardButtonStyle(small: true))
        }
    }
}

struct UpdateSheet: View
{
    static let STEPS = "When it has downloaded, open the file, quit \(AppInfo.name) and drag the new one onto Applications. macOS will ask you to allow it again."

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
            if news.download != nil { Text(Self.STEPS).font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: Theme.SPACE.m)
            {
                Spacer()
                Button("Close") { dismiss() }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
                if news.download != nil
                {
                    Button("Download")
                    {
                        state.download(news)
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

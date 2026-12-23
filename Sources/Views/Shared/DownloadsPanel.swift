import SwiftUI

struct DownloadsPanel: View
{
    static let MAX_HEIGHT: CGFloat = 168
    static let LINE_HEIGHT: CGFloat = 34

    @EnvironmentObject var state: AppState

    var body: some View
    {
        VStack(spacing: 0)
        {
            Hairline()
            HStack(spacing: Theme.SPACE.m)
            {
                Text("Downloads").microText().foregroundStyle(Theme.tertiary)
                Text("\(state.downloads.count)").font(Theme.figure).foregroundStyle(Theme.tertiary)
                Spacer()
            }
            .padding(.horizontal, Theme.SPACE.xl)
            .frame(height: Theme.ROW)
            ScrollView
            {
                VStack(spacing: 0)
                {
                    let names = state.downloadNames
                    ForEach(state.downloads)
                    { item in
                        DownloadRow(item: item, name: names[item.id] ?? item.name).transition(.opacity)
                    }
                }
                .animation(Theme.FADE, value: state.downloads.map(\.id))
            }
            .frame(height: min(Self.MAX_HEIGHT - Theme.ROW - 1, CGFloat(state.downloads.count) * Self.LINE_HEIGHT))
        }
        .background(Theme.sidebar)
    }
}

struct DownloadRow: View
{
    @EnvironmentObject var state: AppState
    @ObservedObject var item: DownloadItem
    var name: String

    var body: some View
    {
        //A refused download has nothing to resume and no progress
        DownloadLine(name: name, fileName: item.name, status: DownloadWords.status(item), statusColour: DownloadWords.colour(item),
                     fraction: item.state == .finished || item.files == nil ? nil : item.fraction, barColour: barColour)
        {
            switch item.state
            {
            case .downloading, .waiting, .checking:
                IconButton(symbol: "pause.fill", help: "Pause") { item.pause() }
                IconButton(symbol: "xmark", help: "Cancel and delete what was downloaded") { state.removeDownload(item) }
            case .paused, .failed:
                if item.files != nil { IconButton(symbol: "play.fill", help: "Resume") { item.start() } }
                IconButton(symbol: "xmark", help: "Cancel and delete what was downloaded") { state.removeDownload(item) }
            case .finished, .cancelled:
                IconButton(symbol: "xmark", help: "Clear from this list") { state.removeDownload(item) }
            }
        }
    }

    private var barColour: Color
    {
        switch item.state
        {
        case .failed: return Theme.bad
        case .paused: return Theme.warn
        default: return Theme.accent
        }
    }
}

@MainActor
enum DownloadWords
{
    static func status(_ item: DownloadItem) -> String
    {
        let progress = Figures.bytes(UInt64(max(0, item.receivedBytes)), of: UInt64(max(0, item.totalBytes)))
        let part = item.partCount > 1 ? "part \(item.currentPart) of \(item.partCount)" : nil //Some models come as several files
        var pieces: [String?]
        switch item.state
        {
        case .waiting: pieces = ["Starting", item.note]
        case .downloading:
            let left = Figures.timeLeft(bytesLeft: item.totalBytes - item.receivedBytes, bytesPerSecond: item.bytesPerSecond)
            pieces = [progress, "\(ByteText.string(Int64(item.bytesPerSecond)))/s", left, part, item.note]
        case .checking: pieces = ["Checking \(progress)", part, item.note]
        case .paused: pieces = ["Paused at \(progress)", part]
        case .finished: pieces = ["Finished"]
        case .failed(let reason): pieces = ["Failed: \(reason)"]
        case .cancelled: pieces = ["Cancelled"]
        }
        return pieces.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func colour(_ item: DownloadItem) -> Color
    {
        switch item.state
        {
        case .failed: return Theme.bad
        case .finished: return Theme.good
        case .paused: return Theme.warn
        default: return Theme.secondary
        }
    }
}

struct DownloadLine<Actions: View>: View
{
    var name: String
    var fileName: String? = nil
    var status: String
    var statusColour: Color = Theme.secondary
    var fraction: Double? = nil //Nil when there is no bar to show
    var barColour: Color = Theme.accent
    @ViewBuilder var actions: Actions

    var body: some View
    {
        HStack(spacing: Theme.SPACE.l)
        {
            //A long status is cut short before the name is
            Text(name).font(Theme.code).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).layoutPriority(1).help(fileName ?? name)
            Spacer(minLength: Theme.SPACE.m)
            Text(status).font(Theme.figure).foregroundStyle(statusColour).lineLimit(1).truncationMode(.tail).help(status)
            if let fraction { ProgressLine(fraction: fraction, colour: barColour).frame(width: 120) }
            HStack(spacing: Theme.SPACE.xxs) { actions }
        }
        .padding(.horizontal, Theme.SPACE.xl)
        .frame(height: DownloadsPanel.LINE_HEIGHT)
        .overlay(alignment: .top) { Hairline() }
    }
}

import SwiftUI
import AppKit

struct DiscoverScreen: View
{
    enum Place: Equatable
    {
        case picks
        case results
        case files
    }

    static let PROMPT = "Search every model on Hugging Face"
    static var opensOn = Place.picks //The snapshots change this

    @EnvironmentObject var state: AppState
    @State private var place = DiscoverScreen.opensOn
    @State private var before = Place.picks
    @State private var query = ""
    @State private var asked = "" //Already being searched, so filling in the field does not search again
    @State private var selected: String?

    var body: some View
    {
        VStack(spacing: 0)
        {
            if place == .files, let repo = state.repoFilesFor
            {
                RepositoryPage(repo: repo, back: PageBack(before == .results ? "Results" : "Find models") { place = before })
            }
            else { search }
            if showsDownloads { DownloadsPanel() }
        }
    }

    //A card shows its own download
    private var showsDownloads: Bool
    {
        if place != .picks { return !state.downloads.isEmpty }
        return PickDownloads.anyBeside(state.picks.map(\.pick), in: state.listedDownloads)
    }

    //The same field on both pages, so typing is not interrupted
    private var search: some View
    {
        PageScroll
        {
            if place == .picks { picks }
            else { PageTop(title: "Search Hugging Face", back: PageBack("Find models") { leaveSearch() }).padding(.bottom, Theme.SPACE.l) }

            SearchField(text: $query, prompt: Self.PROMPT, height: SearchField.PAGE, busy: state.isSearching)
            {
                look(for: query)
            }
            .onChange(of: query)
            { _, text in
                if text == asked || (place == .picks && text.isEmpty) { return }
                asked = text
                place = .results
                state.searchSoon(text) //Waits for a pause in the typing
            }

            if place == .picks { afterPicks }
            else { results }
        }
    }

    private func leaveSearch()
    {
        place = .picks
        (query, asked) = ("", "")
    }

    @ViewBuilder
    private var picks: some View
    {
        let choices = state.picks
        let new = state.models.isEmpty
        PageTop(title: new ? "Pick your first model" : "Find models",
                detail: "A model is the part that does the thinking. " + (choices.isEmpty ? "" : "These suit this Mac, which has \(PlainWords.mac(state.ramBytes)) of memory, up to \(ByteText.string(DiscoverFit.room(state.budget))) of it for a model. ")
                    + "You can swap at any time.")
        if choices.isEmpty
        {
            PageNote(text: "This Mac has \(PlainWords.mac(state.ramBytes)) of memory, which is too little for the models suggested here. A search may still find a smaller one.")
        }
        ForEach(choices)
        { choice in
            PickCard(choice: choice, first: choice.id == choices.first?.id, seeFiles: { open(choice.pick.repo) }, find: { look(for: choice.pick.name) })
                .padding(.top, 18)
        }
        Text("Looking for something else?").font(Theme.heading).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
            .padding(.top, 28).padding(.bottom, Theme.SPACE.l)
    }

    private var afterPicks: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            Button("See the popular ones") { look(for: "") }.buttonStyle(BareButtonStyle(colour: Theme.accent))
            HStack(spacing: Theme.SPACE.xs)
            {
                Text("Already have a model file?").foregroundStyle(Theme.secondary)
                ImportButton(title: "Add it from your Mac", link: true)
            }
            ImportNotice()
        }
        .font(Theme.body)
        .padding(.top, Theme.SPACE.l)
    }

    private func look(for text: String)
    {
        (query, asked, place) = (text, text, .results)
        Task { await state.search(text) }
    }

    @ViewBuilder
    private var results: some View
    {
        if let error = state.searchError
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.m)
            {
                PageText(error, colour: Theme.bad)
                Button("Try again") { Task { await state.search(query) } }.buttonStyle(StandardButtonStyle())
            }
            .padding(.top, Theme.SPACE.xl)
        }
        if state.searchResults.isEmpty && !state.isSearching && state.searchError == nil
        {
            PageText("No models match. Try fewer words, or the model's family name.").padding(.top, Theme.SPACE.xl)
        }
        else if !state.searchResults.isEmpty
        {
            PageList(order: state.searchResults.map(\.id), selection: $selected, onOpen: { open($0) })
            {
                ForEach(state.searchResults)
                { model in
                    ListRow(selected: model.id == selected, height: Theme.ROW_DOUBLE, action: { open(model.id) }) { ResultRow(model: model) }.id(model.id)
                }
            }
            .padding(.horizontal, -Theme.SPACE.s)
            .padding(.top, Theme.SPACE.l)
            .opacity(state.isSearching ? 0.5 : 1) //Old results stay dimmed until the new ones arrive
        }
    }

    private func open(_ repo: String)
    {
        selected = repo
        before = place
        place = .files
        state.openRepository(repo)
    }

    static func publisher(of repo: String) -> String
    {
        repo.split(separator: "/").first.map(String.init) ?? ""
    }

    static func name(of repo: String) -> String
    {
        repo.split(separator: "/").dropFirst().joined(separator: "/")
    }

    //12345 to "12.3k"
    static func short(_ number: Int) -> String
    {
        if number >= 1_000_000 { return String(format: "%.1fM", Double(number) / 1_000_000) }
        if number >= 1_000 { return String(format: "%.1fk", Double(number) / 1_000) }
        return "\(number)"
    }
}

private struct PickCard: View
{
    @EnvironmentObject var state: AppState
    var choice: PickChoice
    var first: Bool
    var seeFiles: () -> Void
    var find: () -> Void
    @State private var asking = false //Waiting for the list of files
    @State private var problem: String?

    var body: some View
    {
        let pick = choice.pick
        let listed = state.listedDownloads
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS_CARD, style: .continuous)
        VStack(alignment: .leading, spacing: 0)
        {
            HStack(spacing: Theme.SPACE.xl)
            {
                VStack(alignment: .leading, spacing: Theme.SPACE.xs)
                {
                    Text(choice.job.rawValue).font(Theme.cardTitle).foregroundStyle(Theme.text).accessibilityAddTraits(.isHeader)
                    PageText(choice.line)
                    Flow(spacing: Theme.SPACE.l, lines: Theme.SPACE.s)
                    {
                        Text(pick.name).font(Theme.code).foregroundStyle(Theme.secondary).lineLimit(1)
                        VerdictWords(choice.verdict, help: choice.runs.reason)
                        if pick.readsPictures { ReadsPictures() }
                        Button("Other sizes") { seeFiles() }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label)
                            .help("Every file of \(pick.repo), with its size and how it fits this Mac")
                            .accessibilityLabel("Other sizes of \(pick.name)")
                    }
                    .padding(.top, Theme.SPACE.xs)
                }
                Spacer(minLength: 0)
                button
            }
            let pictures = PickDownloads.pictures(of: pick, in: listed).map { state.downloads[$0] }
            if let item = PickDownloads.model(of: pick, in: listed).map({ state.downloads[$0] }), state.model(for: pick) == nil
            {
                PickProgress(item: item, pictures: pictures, again: fetch, cancel: { state.cancelDownload(of: pick) }).padding(.top, Theme.SPACE.l)
            }
            else if let pictures { PictureProgress(item: pictures).padding(.top, Theme.SPACE.l) }
            if let problem
            {
                HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.l)
                {
                    PageText(problem, colour: Theme.bad, small: true)
                    Spacer(minLength: 0)
                    Button("Search for it", action: find).buttonStyle(StandardButtonStyle(small: true))
                }
                .padding(.top, Theme.SPACE.l)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .background(Theme.raised, in: shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(choice.job.rawValue)
    }

    @ViewBuilder
    private var button: some View
    {
        let pick = choice.pick
        if let model = state.model(for: pick)
        {
            let ready = state.loadedModel?.modelID == model.id
            Button(ready ? "Start chatting" : "Open and chat")
            {
                state.screen = .chat
                if !ready { state.choose(model) }
            }
            .buttonStyle(PrimaryButtonStyle(large: true))
            .help(ready ? "\(pick.name) is open" : "Open \(pick.name) and go to the chat")
        }
        else if PickDownloads.model(of: pick, in: state.listedDownloads) == nil
        {
            let words = asking ? "Asking Hugging Face" : "Download, \(ByteText.string(pick.totalBytes))"
            Group
            {
                if first { Button(words, action: fetch).buttonStyle(PrimaryButtonStyle(large: true)) }
                else { Button(words, action: fetch).buttonStyle(StandardButtonStyle(large: true)) }
            }
            .disabled(asking)
            .help("From \(pick.repo) on Hugging Face. Licence: Apache 2.0." + (pick.readsPictures ? " \(ByteText.string(pick.pictureBytes)) of it is the file that lets it read pictures." : ""))
            .accessibilityLabel("\(words), \(pick.name)")
        }
    }

    private func fetch()
    {
        asking = true
        problem = nil
        Task
        {
            problem = await state.fetch(choice.pick)
            asking = false
        }
    }
}

//Includes the picture file that comes with it
private struct PickProgress: View
{
    @ObservedObject var item: DownloadItem
    var pictures: DownloadItem?
    var again: () -> Void //For one that was refused before it began
    var cancel: () -> Void

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            if item.files != nil { ProgressLine(fraction: item.fraction, colour: item.state == .paused ? Theme.warn : Theme.accent, height: 6) }
            HStack(spacing: Theme.SPACE.m)
            {
                Text(DownloadWords.status(item)).font(Theme.label).foregroundStyle(DownloadWords.colour(item)).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: Theme.SPACE.m)
                switch item.state
                {
                case .downloading, .waiting, .checking: Button("Pause") { item.pause() }.buttonStyle(StandardButtonStyle(small: true))
                case .paused: Button("Carry on") { item.start() }.buttonStyle(StandardButtonStyle(small: true))
                case .failed: Button("Try again") { if item.files == nil { again() } else { item.start() } }.buttonStyle(StandardButtonStyle(small: true))
                default: EmptyView()
                }
                Button(item.state == .finished ? "Clear" : "Cancel", action: cancel).buttonStyle(StandardButtonStyle(small: true))
                    .help(item.state == .finished ? "" : "Stop, and delete what was downloaded")
            }
            if let pictures { PictureProgress(item: pictures) }
        }
        .accessibilityElement(children: .contain)
    }
}

private struct PictureProgress: View
{
    @ObservedObject var item: DownloadItem

    var body: some View
    {
        if item.state != .finished
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Text("For reading pictures: \(DownloadWords.status(item))").font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                Spacer(minLength: 0)
                switch item.state
                {
                case .paused, .failed: Button("Carry on") { item.start() }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.caption)
                default: EmptyView()
                }
            }
        }
    }
}

//Wraps onto the next line when there is no room
struct Flow: Layout
{
    var spacing: CGFloat = Theme.SPACE.m
    var lines: CGFloat = Theme.SPACE.s

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize
    {
        place(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ())
    {
        for (view, frame) in zip(subviews, place(subviews, width: bounds.width).frames)
        {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (frames: [CGRect], size: CGSize)
    {
        var frames: [CGRect] = []
        var (x, y, tall, widest): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var start = 0
        func finish() { for index in start..<frames.count { frames[index].origin.y = y + (tall - frames[index].height) / 2 } }
        for view in subviews
        {
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width
            {
                finish()
                (x, y, tall, start) = (0, y + tall + lines, 0, frames.count)
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            (x, tall) = (x + size.width + spacing, max(tall, size.height))
            widest = max(widest, x - spacing)
        }
        finish()
        return (frames, CGSize(width: widest, height: y + tall))
    }
}

private struct RepositoryPage: View
{
    @EnvironmentObject var state: AppState
    var repo: String
    var back: PageBack
    @State private var showExtras = false

    var body: some View
    {
        let gated = state.isGated(repo: repo)
        let pick = HuggingFace.recommended(in: state.repoFiles) { state.fit(repo: repo, file: $0).verdict }
        let columns = FileRow.COLUMNS
        PageScroll
        {
            PageTop(title: DiscoverScreen.name(of: repo), detail: detailsLine, back: back)
            Flow
            {
                AbilityMarks(abilities: ModelAbilities(repository: state.repoInfo, extras: state.repoExtras))
                Button("Open on Hugging Face")
                {
                    if let url = HuggingFace.pageURL(repo: repo) { NSWorkspace.shared.open(url) }
                }
                .buttonStyle(StandardButtonStyle())
            }
            .padding(.top, Theme.SPACE.l)
            if gated
            {
                //Said before downloading, not as a failed download afterwards
                PageNote(text: Self.GATED_NOTE, symbol: "lock.fill")
            }
            if let error = state.repoError
            {
                PageText(error, colour: Theme.bad).padding(.top, Theme.SPACE.xl)
                if error != AppState.NO_GGUF_FILES
                {
                    Button("Try again") { Task { await state.loadFiles(repo: repo) } }.buttonStyle(StandardButtonStyle()).padding(.top, Theme.SPACE.m)
                }
            }
            else
            {
                if !gated, let pictures = state.repoPictureFile { PictureFileChoice(repo: repo, file: pictures).padding(.top, Theme.SPACE.l) }
                PageText("The size names, such as Q4_K_M, say how tightly a file is packed. A higher number takes more memory and is closer to the original.", small: true)
                    .padding(.top, Theme.SPACE.l)
                LazyVStack(spacing: 0)
                {
                    DataTableHeader(columns: columns)
                    if state.repoLoading
                    {
                        ForEach(0..<6, id: \.self) { _ in FileRow.placeholder(columns) }
                    }
                    ForEach(state.repoFiles)
                    { file in
                        FileRow(repo: repo, file: file, gated: gated, recommended: pick?.id == file.id ? pick?.label : nil, columns: columns)
                    }
                    if !state.repoExtras.isEmpty { extras(gated: gated, columns: columns) }
                }
                .padding(.horizontal, -2 * Theme.SPACE.m) //Lines up the table's words with the rest of the page
                .padding(.top, Theme.SPACE.l)
                PageText(DiscoverFit.budgetLine(state.budget), colour: Theme.tertiary, small: true).padding(.top, Theme.SPACE.l)
            }
        }
    }

    static let GATED_NOTE = "Needs a Hugging Face account. Localise has no sign-in, so download the file in a browser and add it on My models."

    //Helper files are not models, so they are kept out of the way
    @ViewBuilder
    private func extras(gated: Bool, columns: [DataColumn]) -> some View
    {
        let count = state.repoExtras.count
        HStack(spacing: 0)
        {
            FoldButton(name: "\(PageWords.count(count, "other file")): picture files and add-ons, not models on their own", open: $showExtras)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.SPACE.xl)
        .frame(height: Theme.TABLE_ROW)
        .overlay(alignment: .bottom) { Hairline() }
        if showExtras
        {
            ForEach(state.repoExtras)
            { file in
                FileRow(repo: repo, file: file, gated: gated, recommended: nil, columns: columns)
            }
        }
    }

    private var detailsLine: String
    {
        var pieces = ["From \(DiscoverScreen.publisher(of: repo))"]
        if let info = state.repoInfo
        {
            pieces.append(info.licence.map { "Licence: \($0)" } ?? "Licence not stated")
            if let context = info.contextLength, context > 0 { pieces.append("Remembers up to \(Figures.count(context)) tokens of a chat (context length)") }
        }
        return pieces.joined(separator: ". ") + "."
    }
}

private struct ResultRow: View
{
    var model: HFModel

    var body: some View
    {
        HStack(spacing: Theme.SPACE.l)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: Theme.SPACE.s)
                {
                    RowTitle(text: model.repository, font: Theme.body.weight(.medium), bright: true)
                    if HuggingFace.readsImages(model.pipelineTag)
                    {
                        Image(systemName: "eye").font(.system(size: Theme.ICON.inline)).foregroundStyle(Theme.labelAmber)
                            .help("Listed on Hugging Face as a model that reads pictures")
                            .accessibilityLabel("Listed as reading pictures")
                    }
                    if model.gated
                    {
                        Image(systemName: "lock").font(.system(size: Theme.ICON.inline)).foregroundStyle(Theme.warn)
                            .help("Needs a Hugging Face account")
                            .accessibilityLabel("Needs a Hugging Face account")
                    }
                }
                RowFigure(text: model.publisher, font: Theme.label)
            }
            Spacer(minLength: 0)
            figure(DiscoverScreen.short(model.downloads), "arrow.down", "downloads")
            figure(DiscoverScreen.short(model.likes), "heart", "likes").frame(width: 56, alignment: .trailing)
            Image(systemName: "chevron.right").font(.system(size: Theme.ICON.small, weight: .semibold)).foregroundStyle(Theme.tertiary).accessibilityHidden(true)
        }
    }

    private func figure(_ text: String, _ symbol: String, _ what: String) -> some View
    {
        HStack(spacing: Theme.SPACE.xs)
        {
            RowFigure(text: text)
            Image(systemName: symbol).font(.system(size: Theme.ICON.small)).foregroundStyle(Theme.tertiary)
        }
        .help("\(text) \(what)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(text) \(what)")
    }
}

struct PictureFileChoice: View
{
    @EnvironmentObject var state: AppState
    var repo: String
    var file: HFModelFile

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            Image(systemName: "eye").font(.system(size: Theme.ICON.row)).foregroundStyle(Theme.labelAmber).accessibilityHidden(true)
            if state.isDownloaded(repo: repo, file: file)
            {
                Text("These models read pictures. The picture file they need is already here.").foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
            }
            else
            {
                Text("These models read pictures with one more file.").foregroundStyle(Theme.secondary)
                Spacer(minLength: 0)
                Toggle("Download it too (\(ByteText.string(file.size)))", isOn: $state.withPictureFile)
                    .toggleStyle(.checkbox)
                    .foregroundStyle(Theme.text)
                    .help("\(file.name) is fetched along with whichever model you download. Without it the model still answers in words.")
            }
        }
        .font(Theme.label)
        .lineLimit(1)
        .frame(minHeight: Theme.TABLE_ROW)
    }
}

struct FileRow: View
{
    @EnvironmentObject var state: AppState
    var repo: String
    var file: HFModelFile
    var gated: Bool
    var recommended: String? //Marks the file to pick
    var columns: [DataColumn]

    static let COLUMNS = [DataColumn("File", .fill(min: 180)), DataColumn("Size", .fixed(76), trailing: true), DataColumn("How it runs", .fixed(164)),
                          DataColumn("", .fixed(150), trailing: true)]

    static func placeholder(_ columns: [DataColumn]) -> some View
    {
        DataTableRow
        {
            ForEach(columns.indices, id: \.self)
            { index in
                DataCell(columns[index])
                {
                    RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous).fill(Theme.hover)
                        .frame(width: index == 0 ? 180 : 40, height: 8)
                }
            }
        }
        .accessibilityHidden(true)
    }

    var body: some View
    {
        let size = ModelNames.size(of: file.name)
        DataTableRow
        {
            DataCell(columns[0])
            {
                //The size tells the files apart, so it is never cut short
                if let size, file.kind == .model { Text(size).font(Theme.code).foregroundStyle(Theme.text).fixedSize().help(file.id) }
                if let recommended { Text(recommended).font(Theme.caption).foregroundStyle(Theme.accent).fixedSize() }
                if file.isSplit { Text("\(file.parts.count) parts").font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize() }
                if file.kind != .model
                {
                    Text(file.kind == .projector ? "Picture file" : "Add-on").font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize()
                        .help(file.kind.label)
                }
                Text(file.name).font(Theme.code).foregroundStyle(size == nil || file.kind != .model ? Theme.text : Theme.tertiary).truncationMode(.tail).help(file.id)
            }
            DataCell(columns[1]) { Text(ByteText.string(file.size)).font(Theme.figure).foregroundStyle(Theme.text) }
            DataCell(columns[2])
            {
                if file.kind == .model
                {
                    let runs = state.outlook(repo: repo, file: file)
                    VerdictWords(runs.verdict, help: runs.reason)
                }
            }
            DataCell(columns[3]) { action }
        }
    }

    @ViewBuilder
    private var action: some View
    {
        if state.isDownloaded(repo: repo, file: file)
        {
            Text("Downloaded").font(Theme.caption).foregroundStyle(Theme.good)
            if let model = state.model(from: repo, file: file)
            {
                Button("Open")
                {
                    state.screen = .chat
                    if state.loadedModel?.modelID != model.id { state.choose(model) }
                }
                .buttonStyle(StandardButtonStyle(small: true))
                .help("Open it and go to the chat")
            }
        }
        else if gated
        {
            Text("Needs an account").font(Theme.caption).foregroundStyle(Theme.warn)
                .help("Hugging Face only gives this repository's files to a signed-in account. Localise has no sign-in.")
        }
        else if let item = state.downloadItem(repo: repo, file: file), item.state != .finished
        {
            DownloadProgressLabel(item: item, start: { state.download(repo: repo, file: file) })
        }
        else if recommended != nil
        {
            Button("Download") { state.downloadWithPictures(repo: repo, file: file) }.buttonStyle(PrimaryButtonStyle(small: true))
        }
        else
        {
            Button("Download") { state.downloadWithPictures(repo: repo, file: file) }.buttonStyle(StandardButtonStyle(small: true))
        }
    }
}

//Watches the download itself, so the whole list is not drawn again
struct DownloadProgressLabel: View
{
    @ObservedObject var item: DownloadItem
    var start: () -> Void

    var body: some View
    {
        let percent = "\(Int(item.fraction * 100))%"
        switch item.state
        {
        case .failed(let reason):
            Button("Try again", action: start).buttonStyle(StandardButtonStyle(colour: Theme.bad, small: true)).help(reason)
        case .paused:
            Text(percent).font(Theme.figure).foregroundStyle(Theme.warn)
            ProgressLine(fraction: item.fraction, colour: Theme.warn).frame(width: 64)
            IconButton(symbol: "play.fill", help: "Resume", action: start)
        case .cancelled:
            Text("Cancelled").font(Theme.caption).foregroundStyle(Theme.tertiary)
        case .finished:
            Text("Downloaded").font(Theme.caption).foregroundStyle(Theme.good)
        case .waiting, .downloading, .checking:
            Text(item.state == .checking ? "Checking" : percent).font(Theme.figure).foregroundStyle(Theme.secondary)
            ProgressLine(fraction: item.fraction).frame(width: 64)
            IconButton(symbol: "pause.fill", help: "Pause") { item.pause() }
        }
    }
}

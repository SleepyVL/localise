import SwiftUI
import AppKit

//Lists what is really on disk, so models copied in by hand show too

struct ModelsScreen: View
{
    @EnvironmentObject var state: AppState
    @State private var deleting: LocalModel?
    @State private var deletingForGood: LocalModel? //Asked again when the Bin could not take it

    private var ordered: [LocalModel]
    {
        let loadedID = state.loadedModel?.modelID
        return state.models.sorted
        { first, second in
            if (first.id == loadedID) != (second.id == loadedID) { return first.id == loadedID }
            return first.displayName.localizedCaseInsensitiveCompare(second.displayName) == .orderedAscending
        }
    }

    var body: some View
    {
        VStack(spacing: 0)
        {
            Page(title: "My models", detail: state.models.isEmpty && state.incompleteModels.isEmpty
                 ? "No models yet. Find one that suits this Mac, or add a model file you already have. One put into the models folder by hand shows up here too." : nil)
            {
                if !state.models.isEmpty { memory }
                ImportNotice()
                if !state.models.isEmpty
                {
                    PageSection(title: "On this Mac")
                    {
                        ForEach(ordered) { model in ModelRow(model: model, name: state.name(of: model), remove: { deleting = model }) }
                    }
                }
                if !state.incompleteModels.isEmpty
                {
                    PageSection(title: "Cannot be opened")
                    {
                        ForEach(state.incompleteModels) { model in ProblemRow(model: model, name: state.name(of: model), remove: { deleting = model }) }
                    }
                }
                PageButtons
                {
                    if state.models.isEmpty { Button("Find a model") { state.screen = .discover }.buttonStyle(PrimaryButtonStyle(large: true)) }
                    else { Button("Find more") { state.screen = .discover }.buttonStyle(StandardButtonStyle(large: true)) }
                    ImportButton(title: "Add a model file from this Mac")
                }
                folder
            }
            if !state.downloads.isEmpty { DownloadsPanel() }
        }
        .onAppear { state.rescanModels() }
        .confirmationDialog("Move \(deleting.map(state.name) ?? "") to the Bin?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }))
        {
            Button("Move to the Bin", role: .destructive)
            {
                if let model = deleting
                {
                    if let problem = state.deleteModel(model)
                    {
                        //Some disks have no Bin. Nothing is removed yet, so ask before deleting for good
                        state.modelNotice = "Not moved to the Bin: \(problem)"
                        if state.library.contains(model.url) { deletingForGood = model }
                    }
                    else
                    {
                        state.modelNotice = nil
                    }
                }
                deleting = nil
            }
        }
        message:
        {
            Text(deleteMessage(deleting))
        }
        .confirmationDialog("Delete \(deletingForGood.map(state.name) ?? "") for good?", isPresented: Binding(get: { deletingForGood != nil }, set: { if !$0 { deletingForGood = nil } }))
        {
            Button("Delete for good", role: .destructive)
            {
                if let model = deletingForGood
                {
                    let problem = state.deleteModel(model, permanently: true)
                    state.modelNotice = problem.map { "Not deleted: \($0)" }
                }
                deletingForGood = nil
            }
        }
        message:
        {
            Text("The Bin could not take this model, which happens on some external and network disks. Deleting it here cannot be undone.")
        }
    }

    private var memory: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.l)
        {
            let pools = state.memoryPools
            if pools.isEmpty { MemoryBar(name: "Memory in use", words: "None by a model", fraction: 0) }
            ForEach(pools) { pool in MemoryBar(name: pool.name, words: pool.words, fraction: pool.fraction) }
            PageText(pools.isEmpty ? "No model is open. An open model stays in memory so that it can answer at once."
                     : "One model is open. Close it to get the memory back.", small: true)
                .padding(.top, -Theme.SPACE.xs)
        }
        .padding(.top, 20)
    }

    private var folder: some View
    {
        let any = !state.models.isEmpty || !state.incompleteModels.isEmpty
        let size = (state.models + state.incompleteModels).reduce(UInt64(0)) { $0 + $1.sizeBytes }
        return HStack(spacing: Theme.SPACE.l)
        {
            if any { PageText("\(PageWords.models(state.models.count, broken: state.incompleteModels.count)), \(ByteText.string(size)) on disk.", colour: Theme.tertiary, small: true).fixedSize() }
            Button("Show the folder in Finder") { NSWorkspace.shared.open(state.library.folder) }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label)
            Button("Look again") { state.rescanModels() }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.label)
                .help("Read the folder again, after putting a file in it or taking one out")
        }
        .padding(.top, Theme.SPACE.xl)
    }

    private func deleteMessage(_ model: LocalModel?) -> String
    {
        guard let model else { return "" }
        let list = state.library.filesToDelete(for: model)
        let files = list.count == 1 ? "its file" : "its \(list.count) files"
        let reader = model.pictureReader.flatMap { list.contains($0.url) ? $0.sizeBytes : nil } ?? 0
        return "This moves \(files) (\(ByteText.string(model.sizeBytes + reader))) out of the models folder and into the Bin. It can be put back from there until the Bin is emptied."
    }
}

private struct MemoryBar: View
{
    var name: String
    var words: String
    var fraction: Double

    var body: some View
    {
        VStack(alignment: .leading, spacing: 7)
        {
            HStack
            {
                Text(name).font(Theme.body.weight(.medium)).foregroundStyle(Theme.text)
                Spacer()
                Text(words).font(Theme.body).foregroundStyle(Theme.text)
            }
            ProgressLine(fraction: fraction, colour: Theme.good, height: 8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(words)
    }
}

private struct ModelRow: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var name: String
    var remove: () -> Void

    var body: some View
    {
        let estimate = state.estimate(for: model)
        let open = state.loadedModel?.modelID == model.id
        let opening = state.loadingModel?.id == model.id
        let abilities = ModelAbilities(model)
        PageRow(title: name, detail: "\(ByteText.string(model.sizeBytes)) on disk. \(open ? "Used today" : PageWords.lastUsed(state.settings.modelUse[model.id]?.lastLoaded))",
                readsPictures: abilities.vision == .ready, folded: { details(estimate, abilities) })
        {
            if open { VerdictWords("In use", colour: Theme.good) }
            else if opening { StatusWord(text: "Opening", colour: Theme.secondary, busy: true) }
            else if let runs = state.outlook(for: model) { VerdictWords(runs.verdict, help: runs.reason) }
            else { VerdictWords("Fit not known", colour: Theme.warn, help: "This file's header could not be read.") }
            ModelRowMenu(model: model, name: name, remove: remove)
            if open { Button("Close") { state.unload() }.buttonStyle(StandardButtonStyle(large: true)).help("Close it and get the memory back").accessibilityLabel("Close \(name)") }
            else
            {
                Button("Open")
                {
                    state.screen = .chat
                    state.choose(model)
                }
                .buttonStyle(StandardButtonStyle(large: true))
                .disabled(opening)
                .help("Open it and go to the chat")
                .accessibilityLabel("Open \(name)")
            }
        }
    }

    @ViewBuilder
    private func details(_ estimate: LoadEstimate?, _ abilities: ModelAbilities) -> some View
    {
        VStack(alignment: .leading, spacing: 0)
        {
            DetailRow("File", model.fileName + (model.isSplit ? " and the rest of its \(model.partCount) parts" : ""), code: true)
            DetailRow("From", "\(model.publisher)/\(model.repository)", code: true)
            DetailRow("Compressed to", model.quantisation.isEmpty ? "Not stated" : model.quantisation, code: true)
            if let info = model.info
            {
                DetailRow("Kind", [info.architecture, model.sizeLabel].filter { !$0.isEmpty }.joined(separator: ", "), code: true)
                if let estimate
                {
                    DetailRow("Remembers of a chat", "\(Figures.count(estimate.contextLength)) of \(Figures.count(info.contextLength)) tokens (context length)")
                        .help("Opening it would use \(Figures.count(estimate.contextLength)) tokens of context. The model allows \(Figures.count(info.contextLength)).")
                }
            }
            if let estimate
            {
                DetailRow("Layers on the graphics card", "\(estimate.gpuLayers) of \(estimate.totalLayers)")
                if let runs = state.outlook(for: model) { DetailRow("How it runs", runs.reason) }
            }
            let can = [abilities.vision == .ready ? "read pictures" : nil, abilities.thinks ? "think before it answers" : nil, abilities.usesTools ? "use tools" : nil].compactMap { $0 }
            if !can.isEmpty { DetailRow("Can", can.joined(separator: ", ")) }
            if let reader = model.pictureReader { DetailRow("Picture file", "\(reader.fileName), \(ByteText.string(reader.sizeBytes))", code: true) }
            if abilities.vision == .fileMissing
            {
                HStack(spacing: Theme.SPACE.l)
                {
                    PageText("Made to read pictures, but the file it needs for that is not here.", small: true)
                    PictureFileButton(model: model)
                }
                .padding(.top, Theme.SPACE.m)
            }
        }
    }
}

private struct ModelRowMenu: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var name: String
    var remove: () -> Void
    @State private var hovering = false

    var body: some View
    {
        Menu
        {
            if model.isReady { Button("Choose how it opens…") { state.openLoadSettings(model.id) } }
            Button("Show in Finder")
            {
                //Selects every file of the model
                NSWorkspace.shared.activateFileViewerSelecting(model.parts.isEmpty ? [model.url.deletingLastPathComponent()] : model.parts)
            }
            if model.isReady, case .file(let file)? = state.pictureOffer(for: model), model.pictureReader == nil, state.pictureDownload(for: model) == nil
            {
                Button("Get the picture file (\(ByteText.string(file.size)))") { state.downloadPictureFile(for: model) }
            }
            Divider()
            Button("Move to the Bin…", role: .destructive, action: remove)
        }
        label:
        {
            Image(systemName: "ellipsis").font(.system(size: Theme.ICON.bar, weight: .medium)).foregroundStyle(hovering ? Theme.text : Theme.secondary)
                .frame(width: Theme.CONTROL, height: Theme.CONTROL)
                .background(hovering ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help("More")
        .accessibilityLabel("More for \(name)")
    }
}

private struct ProblemRow: View
{
    var model: LocalModel
    var name: String
    var remove: () -> Void

    var body: some View
    {
        PageRow(title: name, detail: reason)
        {
            VerdictWords(unreadable ? "Unreadable" : "Incomplete", colour: Theme.warn)
            Text(ByteText.string(model.sizeBytes)).font(Theme.label).foregroundStyle(Theme.tertiary)
            ModelRowMenu(model: model, name: name, remove: remove)
        }
    }

    private var unreadable: Bool
    {
        if case .unreadable = model.status { return true }
        return false
    }

    private var reason: String
    {
        switch model.status
        {
        case .incomplete(let why), .unreadable(let why): return why
        default: return "\(model.publisher)/\(model.repository)"
        }
    }
}

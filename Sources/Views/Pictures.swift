import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
enum ThumbnailCache
{
    private static let cache: NSCache<NSString, NSImage> =
    {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func ready(_ key: String) -> NSImage? { cache.object(forKey: key as NSString) }

    //Off the main thread, which may be drawing a reply
    static func make(_ key: String, longest: Int, _ data: @escaping @Sendable () -> Data?) async -> NSImage?
    {
        if let image = ready(key) { return image }
        let made = await Task.detached(priority: .userInitiated) { data().flatMap { PicturePreparer.thumbnail($0, longest: longest) } }.value
        guard let made else { return nil }
        let image = NSImage(cgImage: made, size: NSSize(width: made.width, height: made.height))
        cache.setObject(image, forKey: key as NSString, cost: made.width * made.height * 4)
        return image
    }
}

//Keeps its room from the start, so nothing moves when it loads
struct PictureImage: View
{
    var id: String
    var longest: Int //Pixels
    var fill = false
    var load: @Sendable () -> Data?
    @State private var image: NSImage?
    @State private var failed = false

    private var key: String { "\(id) \(longest)" }

    var body: some View
    {
        ZStack
        {
            Theme.hover
            if let image = image ?? ThumbnailCache.ready(key)
            {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: fill ? .fill : .fit)
            }
            else if failed
            {
                Image(systemName: "photo.badge.exclamationmark").font(.system(size: Theme.ICON.bar)).foregroundStyle(Theme.tertiary)
                    .help("This picture is no longer on this Mac")
            }
        }
        .task(id: key)
        {
            image = await ThumbnailCache.make(key, longest: longest, load)
            failed = image == nil
        }
    }
}

struct PictureChip: View
{
    static let HEIGHT: CGFloat = 44
    static let THUMB: CGFloat = 36

    var id: String
    var name: String
    var pixels: Int
    var usualPixels: Int //Above this, full detail makes a difference
    var fullDetail: Bool
    var detailHelp: String
    var load: @Sendable () -> Data?
    var setDetail: (Bool) -> Void
    var remove: () -> Void

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        let load = load
        HStack(spacing: Theme.SPACE.m)
        {
            PictureImage(id: id, longest: 96, fill: true, load: { load() })
                .frame(width: PictureChip.THUMB, height: PictureChip.THUMB)
                .clipShape(RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                Text(name).font(Theme.captionStrong).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).frame(maxWidth: 130, alignment: .leading)
                if pixels > usualPixels
                {
                    Button { setDetail(!fullDetail) }
                    label:
                    {
                        HStack(spacing: Theme.SPACE.xs)
                        {
                            Image(systemName: fullDetail ? "checkmark.square.fill" : "square").font(.system(size: Theme.ICON.small))
                            Text("Full detail").font(Theme.caption)
                        }
                    }
                    .buttonStyle(BareButtonStyle(colour: fullDetail ? Theme.accent : Theme.secondary))
                    .help(detailHelp)
                    .accessibilityLabel("Full detail")
                    .accessibilityAddTraits(fullDetail ? .isSelected : [])
                }
                else
                {
                    Text("Sent as it is").font(Theme.caption).foregroundStyle(Theme.tertiary).help("This picture is small enough to be sent whole")
                }
            }
            .fixedSize()
            IconButton(symbol: "xmark", help: "Take \(name) out", action: remove)
        }
        .padding(.leading, Theme.SPACE.xs)
        .padding(.trailing, Theme.SPACE.xxs)
        .frame(height: PictureChip.HEIGHT)
        .background(Theme.window, in: shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct AttachedPictures: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        ScrollView(.horizontal)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                ForEach(state.attached)
                { picture in
                    PictureChip(id: picture.id.uuidString, name: picture.name, pixels: picture.width * picture.height,
                                usualPixels: state.loadedModel?.pictureSizes.normal ?? PictureSizes().normal, fullDetail: picture.fullDetail,
                                detailHelp: state.fullDetailHelp, load: { picture.data },
                                setDetail: { full in change(picture.id) { $0.fullDetail = full } },
                                remove: { state.attached.removeAll { $0.id == picture.id } })
                }
                if state.preparingPictures > 0
                {
                    ProgressView().controlSize(.small).frame(width: PictureChip.HEIGHT, height: PictureChip.HEIGHT).help("Getting the picture ready")
                }
            }
        }
        .scrollIndicators(.never)
        .frame(height: PictureChip.HEIGHT)
    }

    private func change(_ id: UUID, _ edit: (inout PreparedPicture) -> Void)
    {
        guard let index = state.attached.firstIndex(where: { $0.id == id }) else { return }
        edit(&state.attached[index])
    }
}

struct MessagePictures: View
{
    static let LARGE = CGSize(width: 280, height: 200)
    static let SMALL = CGSize(width: 150, height: 110)

    @EnvironmentObject var state: AppState
    var message: ChatMessage

    var body: some View
    {
        let pictures = message.pictures ?? []
        let room = pictures.count == 1 ? MessagePictures.LARGE : MessagePictures.SMALL
        ViewThatFits(in: .horizontal)
        {
            rows(pictures, of: 4, room: room)
            rows(pictures, of: 3, room: room)
            rows(pictures, of: 2, room: room)
            rows(pictures, of: 1, room: room)
        }
    }

    private func rows(_ pictures: [ChatPicture], of count: Int, room: CGSize) -> some View
    {
        VStack(alignment: .trailing, spacing: Theme.SPACE.m)
        {
            ForEach(Array(stride(from: 0, to: pictures.count, by: count)), id: \.self)
            { start in
                HStack(spacing: Theme.SPACE.m) { ForEach(pictures[start..<min(start + count, pictures.count)]) { tile($0, room: room) } }
            }
        }
    }

    private func tile(_ picture: ChatPicture, room: CGSize) -> some View
    {
        let url = state.currentID.flatMap { state.conversationStore.pictures.url(of: picture, in: $0) }
        let size = MessagePictures.fitted(width: picture.width, height: picture.height, in: room)
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        return Button { state.view(picture) }
        label:
        {
            PictureImage(id: picture.id.uuidString, longest: Int(max(size.width, size.height)) * 2) { url.flatMap { try? Data(contentsOf: $0) } }
                .frame(width: size.width, height: size.height)
                .clipShape(shape)
                .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
                .overlay(alignment: .bottomTrailing)
                {
                    if picture.fullDetail == true
                    {
                        Text("Full detail").font(Theme.captionStrong).foregroundStyle(Theme.text).padding(.horizontal, Theme.SPACE.s).frame(height: Theme.BADGE)
                            .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous)).padding(Theme.SPACE.xs)
                    }
                }
        }
        .buttonStyle(.plain)
        .help("\(picture.name). Click to open it larger.")
        .accessibilityLabel("Picture: \(picture.name)")
        .contextMenu
        {
            Button("Open") { state.view(picture) }
            if let url
            {
                Button("Copy") { if let image = NSImage(contentsOf: url) { NSPasteboard.general.clearContents(); NSPasteboard.general.writeObjects([image]) } }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if picture.width * picture.height > (state.loadedModel?.pictureSizes.normal ?? PictureSizes().normal)
            {
                Divider()
                Button(picture.fullDetail == true ? "Ask again in normal detail" : "Ask again in full detail") { state.changeDetail(of: picture, in: message) }
                    .disabled(state.isGenerating || state.loadedModel?.seesPictures != true)
            }
        }
    }

    //Never enlarged
    static func fitted(width: Int, height: Int, in room: CGSize) -> CGSize
    {
        guard width > 0, height > 0 else { return CGSize(width: room.height, height: room.height) }
        let scale = min(room.width / CGFloat(width), room.height / CGFloat(height), 1)
        return CGSize(width: max(CGFloat(width) * scale, 28).rounded(), height: max(CGFloat(height) * scale, 28).rounded())
    }
}

struct PictureViewer: View
{
    @EnvironmentObject var state: AppState
    var picture: ViewedPicture

    //Keeps the sheet inside the window
    private var room: CGSize
    {
        let window = NSApp.mainWindow?.contentLayoutRect.size ?? CGSize(width: 1100, height: 720)
        return CGSize(width: max(window.width - 80, 420), height: max(window.height - 140, 200))
    }

    var body: some View
    {
        let url = picture.url
        let size = MessagePictures.fitted(width: picture.width, height: picture.height, in: room)
        let width = max(size.width, 420)
        VStack(spacing: 0)
        {
            PictureImage(id: url.path, longest: 2 * Int(max(size.width, size.height))) { try? Data(contentsOf: url) }
                .frame(width: size.width, height: size.height)
                .frame(width: width)
                .frame(minHeight: 160)
                .background(Theme.window)
            Hairline()
            HStack(spacing: Theme.SPACE.m)
            {
                Text(picture.name).font(Theme.labelStrong).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                Text("\(picture.width) by \(picture.height)").font(Theme.figure).foregroundStyle(Theme.tertiary).fixedSize()
                Spacer(minLength: Theme.SPACE.m)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.buttonStyle(StandardButtonStyle())
                Button("Close") { state.viewedPicture = nil }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(Theme.SPACE.l)
        }
        .frame(width: width)
        .background(Theme.sidebar)
    }
}

//Looking only asks for a list of files. Nothing is downloaded without the click
struct PictureFileButton: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel
    var link = false

    var body: some View
    {
        Group
        {
            if let item = state.pictureDownload(for: model), item.state != .finished
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    Text("Picture file").font(Theme.caption).foregroundStyle(Theme.tertiary)
                    DownloadProgressLabel(item: item, start: { state.downloadPictureFile(for: model) })
                }
            }
            else if case .file(let file)? = state.pictureOffer(for: model)
            {
                let words = "Get the picture file (\(ByteText.string(file.size)))"
                let help = "\(state.name(of: model)) was made to read pictures. It needs \(file.name) for that, from \(model.publisher)/\(model.repository)."
                if link { Button(words) { state.downloadPictureFile(for: model) }.buttonStyle(BareButtonStyle(colour: Theme.accent)).font(Theme.caption).help(help) }
                else { Button(words) { state.downloadPictureFile(for: model) }.buttonStyle(PrimaryButtonStyle(small: true)).help(help) }
            }
            else if !link
            {
                switch state.pictureOffer(for: model)
                {
                case nil where ["imported", "local"].contains(model.publisher):
                    Text("Put the picture file made for this model, usually named mmproj, in the same folder.").font(Theme.caption).foregroundStyle(Theme.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                case .looking?: Text("Looking for the file").font(Theme.caption).foregroundStyle(Theme.tertiary)
                case .some(.none): Text("The place this model came from does not list one. A file named mmproj put beside the model works too.")
                        .font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true)
                default: Button("Look for it") { Task { await state.lookForPictureFile(model) } }.buttonStyle(StandardButtonStyle(small: true))
                }
            }
        }
        .fixedSize(horizontal: link, vertical: false)
        .task(id: model.id) { await state.lookForPictureFile(model) }
    }
}

struct VisionHelp: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        let model = state.models.first { $0.id == state.loadedModel?.modelID }
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            Text("Pictures are off").font(Theme.heading).foregroundStyle(Theme.text)
            Text(state.pictureRefusal ?? "This model can read pictures now.").font(Theme.label).foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let model
            {
                switch state.vision
                {
                case .fileMissing: PictureFileButton(model: model)
                case .reloadDue: Button("Open it again") { state.loadSelectedModel() }.buttonStyle(PrimaryButtonStyle(small: true)).disabled(state.isGenerating)
                case .blind where state.modelSettings(model.id).pictures == false:
                    Button("Switch pictures on") { state.updateModelSettings(model.id) { $0.pictures = nil } }.buttonStyle(StandardButtonStyle(small: true))
                case .none: Button("Show my models") { state.screen = .models }.buttonStyle(StandardButtonStyle(small: true))
                default: EmptyView()
                }
            }
        }
        .padding(Theme.SPACE.l)
        .frame(width: 300, alignment: .leading)
        .background(Theme.sidebar)
    }
}

struct PicturesControl: View
{
    @EnvironmentObject var state: AppState
    var model: LocalModel

    var body: some View
    {
        if let reader = model.pictureReader
        {
            let on = state.modelSettings(model.id).pictures != false
            let estimate = state.estimate(for: model)
            KeyValueRow(label: "Pictures", height: Theme.CONTROL)
            {
                Text(words(estimate, on: on)).font(Theme.caption).foregroundStyle(estimate?.pictures == nil ? Theme.tertiary : Theme.text).lineLimit(1)
                Toggle("Pictures", isOn: Binding(get: { on }, set: { wanted in state.updateModelSettings(model.id) { $0.pictures = wanted ? nil : false } }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(Theme.accent)
            }
            .help(help(estimate, reader))
        }
    }

    private func words(_ estimate: LoadEstimate?, on: Bool) -> String
    {
        guard on else { return "Off" }
        guard let plan = estimate?.pictures else { return "Left out" }
        if state.budget.unified { return "On" }
        return plan.onCard ? "On the graphics card" : "In normal memory"
    }

    private func help(_ estimate: LoadEstimate?, _ reader: PictureReader) -> String
    {
        var text = "Lets this model read pictures, with \(reader.fileName)."
        if let plan = estimate?.pictures { text += " It takes \(ByteText.string(plan.totalBytes)). " + plan.reason }
        else if let why = estimate?.picturesLeftOut { text += " " + why }
        else if let why = state.picturesRefused[model.id] { text += " The engine did not start with it. " + why }
        return text + " Off saves the memory. A change applies the next time the model loads."
    }
}

enum PicturePasteboard
{
    static let TYPES: [NSPasteboard.PasteboardType] = [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier), NSPasteboard.PasteboardType(UTType.heic.identifier)]

    static func files(_ board: NSPasteboard) -> [URL]
    {
        let found = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return found.filter { !$0.hasDirectoryPath && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true } //A folder is left to the text view, which takes its path
    }

    //Copied text can come with a picture of itself, so words win over the picture
    static func pictures(_ board: NSPasteboard) -> [PictureSource]
    {
        let files = files(board)
        if !files.isEmpty { return files.map { .file($0) } }
        if let words = board.string(forType: .string), !words.isEmpty { return [] }
        if board.availableType(from: TYPES) == nil, let data = board.data(forType: .pdf) { return [.data(data, name: "Pasted.pdf")] }
        guard let type = board.availableType(from: TYPES), let data = board.data(forType: type) else { return [] }
        return [.data(data, name: "Pasted picture")]
    }

    static func hasPictures(_ board: NSPasteboard) -> Bool
    {
        if !files(board).isEmpty { return true }
        return board.availableType(from: [.string]) == nil && board.availableType(from: TYPES + [.pdf]) != nil
    }
}

extension View
{
    func takesPictures(_ state: AppState, over: Binding<Bool>) -> some View
    {
        onDrop(of: [.fileURL, .image], isTargeted: over)
        { providers in
            Task { @MainActor in state.add(await PictureDrop.read(providers)) }
            return true
        }
    }
}

enum PictureDrop
{
    static func read(_ providers: [NSItemProvider]) async -> [PictureSource]
    {
        var sources: [PictureSource] = []
        for provider in providers
        {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier), let url = await url(provider) { sources.append(.file(url)) }
            else if let data = await data(provider) { sources.append(.data(data, name: provider.suggestedName ?? "Dropped picture")) }
        }
        return sources
    }

    private static func url(_ provider: NSItemProvider) async -> URL?
    {
        await withCheckedContinuation
        { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }

    private static func data(_ provider: NSItemProvider) async -> Data?
    {
        await withCheckedContinuation
        { continuation in
            _ = provider.loadDataRepresentation(for: .image) { data, _ in continuation.resume(returning: data) }
        }
    }
}

import Foundation

struct ViewedPicture: Identifiable, Equatable
{
    var id: String { url.path }
    var url: URL
    var name: String
    var width: Int
    var height: Int
}

enum PictureOffer: Equatable
{
    case looking
    case none
    case file(HFModelFile)
}

enum VisionState: Equatable
{
    case none
    case ready
    case fileMissing
    case reloadDue //The file is here now, but the model was loaded without it
    case blind(String) //It should see but does not, with the reason
}

@MainActor
extension AppState
{
    static let MAX_ATTACHED = 8 //In one message

    var vision: VisionState
    {
        guard let loaded = loadedModel else { return .none }
        if loaded.seesPictures { return .ready }
        guard let model = models.first(where: { $0.id == loaded.modelID }) else { return .none }
        if model.pictureReader == nil { return model.info?.takesPictures == true ? .fileMissing : .none }
        if modelSettings(model.id).pictures != false, loaded.options?.pictures == nil, estimate(for: model)?.pictures != nil { return .reloadDue }
        return .blind(loaded.picturesProblem ?? "The engine says that it cannot read pictures with this model.")
    }

    //nil when one can be added
    var pictureRefusal: String?
    {
        guard let loaded = loadedModel else
        {
            //Nothing loaded, so go by the one Send would load
            guard let next = loadingModel ?? modelToLoad else { return "Open a model first. One marked Vision can read pictures." }
            if next.pictureReader == nil { return "\(name(of: next)) cannot read pictures as it is. Models that can are marked Vision." }
            return modelSettings(next.id).pictures == false ? "Pictures are switched off for \(name(of: next)), under Advanced in the chat settings." : nil
        }
        switch vision
        {
        case .ready: return nil
        case .none: return "\(name(of: loaded)) cannot read pictures. Models that can are marked Vision."
        case .fileMissing: return "\(name(of: loaded)) was made to read pictures, but the file it needs for that is not on this Mac."
        case .reloadDue: return "\(name(of: loaded)) was opened without its picture file. Open it again to add pictures."
        case .blind(let reason): return reason
        }
    }

    func attach(_ sources: [PictureSource])
    {
        if sources.isEmpty { return }
        if let refusal = pictureRefusal
        {
            pictureNotice = refusal
            return
        }
        pictureNotice = nil
        let room = max(AppState.MAX_ATTACHED - attached.count - preparingPictures, 0)
        if sources.count > room { pictureNotice = "A message can hold \(AppState.MAX_ATTACHED) pictures." }
        let taken = Array(sources.prefix(room))
        preparingPictures += taken.count
        Task
        {
            for source in taken //One at a time to save memory
            {
                let result = await Task.detached(priority: .userInitiated) { Result { try source.prepare() } }.value
                preparingPictures -= 1
                switch result
                {
                case .success(let picture): attached.append(picture)
                case .failure(let error): pictureNotice = error.localizedDescription
                }
            }
        }
    }

    var fullDetailHelp: String
    {
        let times = budgetInUse.pictures.fullTimes
        return "Full detail is for small print. The picture is sent larger, and the model takes about \(times == 3 ? "three" : "\(times)") times as long to read it."
    }

    func changeDetail(of picture: ChatPicture, in message: ChatMessage)
    {
        let pictures = (message.pictures ?? []).map
        { one in
            var one = one
            if one.id == picture.id { one.fullDetail = one.fullDetail == true ? nil : true }
            return one
        }
        edit(messageID: message.id, newText: message.content, pictures: pictures)
    }

    func view(_ picture: ChatPicture)
    {
        guard let chat = currentID, let url = conversationStore.pictures.url(of: picture, in: chat) else { return }
        viewedPicture = ViewedPicture(url: url, name: picture.name, width: picture.width, height: picture.height)
    }

    private func repository(of model: LocalModel) -> String { "\(model.publisher)/\(model.repository)" }

    func pictureOffer(for model: LocalModel) -> PictureOffer? { pictureOffers[repository(of: model)] }

    //Asks once per repository and downloads nothing. A model of your own is never looked up
    func lookForPictureFile(_ model: LocalModel) async
    {
        let repo = repository(of: model)
        guard !["imported", "local"].contains(model.publisher), model.pictureReader == nil, model.info?.takesPictures == true, pictureOffers[repo] == nil else { return }
        pictureOffers[repo] = .looking
        do
        {
            let files = try await HuggingFace.listFiles(repo: repo)
            let file = PictureReaders.listed(for: model.fileName, among: HuggingFace.extraFiles(from: files), models: HuggingFace.modelFiles(from: files).map(\.name))
            pictureOffers[repo] = file.map { .file($0) } ?? PictureOffer.none
        }
        catch let failure as HFFailure where failure.kind == .notFound || failure.kind == .needsAccount { pictureOffers[repo] = PictureOffer.none }
        catch { pictureOffers[repo] = nil } //May be offline, so it can ask again
    }

    func pictureDownload(for model: LocalModel) -> DownloadItem?
    {
        guard case .file(let file)? = pictureOffer(for: model) else { return nil }
        return downloadItem(repo: repository(of: model), file: file)
    }

    func downloadPictureFile(for model: LocalModel)
    {
        guard case .file(let file)? = pictureOffer(for: model) else { return }
        download(repo: repository(of: model), file: file)
    }

    func listedPictureFile(for file: HFModelFile) -> HFModelFile?
    {
        guard file.kind == .model, repoInfo?.readsImages == true else { return nil }
        return PictureReaders.listed(for: file.name, among: repoExtras, models: repoFiles.map(\.name))
    }

    var repoPictureFile: HFModelFile?
    {
        let all = Set(repoFiles.map { listedPictureFile(for: $0)?.id })
        guard all.count == 1, let first = repoFiles.first else { return nil }
        return listedPictureFile(for: first)
    }

    func downloadWithPictures(repo: String, file: HFModelFile)
    {
        if withPictureFile, let pictures = listedPictureFile(for: file), !isDownloaded(repo: repo, file: pictures) { download(repo: repo, file: pictures) }
        download(repo: repo, file: file)
    }

    //The engine must support it and so must the model's template
    var canSwitchThinking: Bool
    {
        guard let loaded = loadedModel else { return false }
        return ChatTemplate.canSwitchThinking(models.first { $0.id == loaded.modelID }?.info?.chatTemplate, offRequestBody: thinkingOffRequestBody)
    }

    var thinkingLevels: ThinkingLevels?
    {
        guard let loaded = loadedModel else { return nil }
        return ChatTemplate.thinkingLevels(models.first { $0.id == loaded.modelID }?.info?.chatTemplate)
    }

    var canLimitThinking: Bool
    {
        guard let loaded = loadedModel, engineInUse?.manifest.reasoning?.value?.budgetRequestKey != nil else { return false }
        return ChatTemplate.thinks(models.first { $0.id == loaded.modelID }?.info?.chatTemplate)
    }

    //nil when thinking is off or cannot be limited
    func thinkingLimit(for chat: Conversation) -> ThinkingLimit?
    {
        guard chat.thinkingOff != true, canLimitThinking, let loaded = loadedModel, let way = engineInUse?.manifest.reasoning?.value, let key = way.budgetRequestKey else { return nil }
        return ThinkingLimit(choice: chat.thinkingLimit, contextLength: loaded.contextLength, limitKey: key, messageKey: way.budgetMessageKey, countStale: chat.countStale == true)
    }

    var thinkingLevelName: String?
    {
        guard current?.thinkingOff != true, let levels = thinkingLevels else { return nil }
        let word = current?.thinkingLevel.flatMap { levels.words.contains($0) ? $0 : nil } ?? levels.usual
        return word.map(ThinkingLevels.name)
    }
}

enum PictureSource
{
    case file(URL)
    case data(Data, name: String)

    func prepare() throws -> PreparedPicture
    {
        switch self
        {
        case .file(let url): return try PicturePreparer.prepare(contentsOf: url)
        case .data(let data, let name): return try PicturePreparer.prepare(data, name: name)
        }
    }
}

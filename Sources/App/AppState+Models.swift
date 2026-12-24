import Foundation

struct MemoryPool: Equatable, Identifiable
{
    var name: String
    var bytes: UInt64
    var whole: UInt64
    var estimated: Bool

    var id: String { name }
    var fraction: Double { whole > 0 ? Double(bytes) / Double(whole) : 0 }
    var words: String { PlainWords.part(bytes, of: whole, about: estimated) }
}

@MainActor
extension AppState
{
    static let NO_GGUF_FILES = "This repository has no GGUF files."

    //Blocks, so only use it when there is no window
    func refreshModels()
    {
        scanNumber += 1
        show(library.scanAll())
    }

    @discardableResult
    func rescanModels() -> Task<Void, Never>
    {
        scanNumber += 1
        let (mine, library) = (scanNumber, library)
        return Task
        {
            let all = await Task.detached(priority: .userInitiated) { library.scanAll() }.value
            if mine == scanNumber { show(all) }
        }
    }

    private func show(_ all: [LocalModel])
    {
        let ready = all.filter { $0.isReady }
        if ready != models { models = ready }
        let incomplete = all.filter { !$0.isReady && $0.status != .downloading }
        if incomplete != incompleteModels { incompleteModels = incomplete }
        if selectedModelID == nil || !models.contains(where: { $0.id == selectedModelID })
        {
            //nil when there are several and none was ever used
            selectedModelID = ModelPicking.starting(models, uses: settings.modelUse, lastID: settings.lastModelID)?.id
        }
    }

    var selectedModel: LocalModel? { models.first { $0.id == selectedModelID } }

    //Moves to the Bin unless told to delete. Returns nil when it worked, else the reason
    @discardableResult
    func deleteModel(_ model: LocalModel, permanently: Bool = false) -> String?
    {
        if loadedModel?.modelID == model.id { unload() }
        var problem: String?
        do
        {
            try library.delete(model, toBin: !permanently)
            settings.perModel.removeValue(forKey: model.id)
            settings.modelUse.removeValue(forKey: model.id)
            models.removeAll { $0.id == model.id }
        }
        catch let error as LibraryError
        {
            problem = error.message
        }
        catch
        {
            problem = error.localizedDescription
        }
        rescanModels()
        return problem
    }

    //Copying can take minutes, so it runs in the background
    func importModel(from url: URL, mode: ImportMode) async
    {
        guard !isImporting else { return }
        isImporting = true
        modelNotice = nil
        importedModel = nil
        let folder = library.folder
        let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated)
        {
            do { return .success(try ModelLibrary(folder: folder).importFile(url, mode: mode)) }
            catch { return .failure(error) }
        }.value
        isImporting = false
        switch outcome
        {
        case .success(let stored):
            await rescanModels().value
            //The models folder can be a link, so compare the real paths
            importedModel = models.first { $0.isAt(stored) }?.url
            if importedModel == nil { modelNotice = "\(stored.lastPathComponent) was added, but it cannot be opened. My models says why." }
        case .failure(let error as LibraryError):
            modelNotice = error.message
        case .failure(let error):
            modelNotice = "The import failed: \(error.localizedDescription)"
        }
    }

    var memoryPools: [MemoryPool]
    {
        guard let loaded = loadedModel, let use = memoryUse else { return [] }
        guard use.onCard else { return [MemoryPool(name: "Memory in use", bytes: use.bytes, whole: ramBytes, estimated: use.estimated)] }
        let measured = max(engineMemory.inUseBytes, engineReport.hostBytes)
        return [MemoryPool(name: "Memory in use", bytes: measured > 0 ? measured : loaded.estimate.ramBytes, whole: ramBytes, estimated: measured == 0),
                MemoryPool(name: "On the graphics card", bytes: use.bytes, whole: budgetInUse.cardBytes, estimated: use.estimated)]
    }

    //Waits until typing pauses
    func searchSoon(_ query: String)
    {
        searchDebouncer.schedule { [weak self] in await self?.search(query) }
    }

    func search(_ query: String) async
    {
        searchDebouncer.cancel()
        searchNumber += 1
        let mine = searchNumber
        isSearching = true
        searchError = nil
        defer { if mine == searchNumber { isSearching = false } }
        do
        {
            let found = try await HuggingFace.search(query.trimmingCharacters(in: .whitespaces))
            guard mine == searchNumber else { return } //A newer search was started meanwhile
            searchResults = found
        }
        catch let failure as HFFailure
        {
            guard mine == searchNumber else { return }
            searchError = failure.message
        }
        catch
        {
        }
    }

    func openRepository(_ repo: String)
    {
        if repoFilesFor == repo, repoError == nil { return }
        (repoFilesFor, repoFiles, repoExtras, repoInfo, repoError, repoLoading) = (repo, [], [], nil, nil, true)
        Task { await loadFiles(repo: repo) }
    }

    func loadFiles(repo: String) async
    {
        repoFilesFor = repo
        repoFiles = []
        repoExtras = []
        repoInfo = nil
        repoError = nil
        repoLoading = true
        defer { if repoFilesFor == repo { repoLoading = false } }
        async let details = try? HuggingFace.repoInfo(repo: repo)
        do
        {
            let files = try await HuggingFace.listFiles(repo: repo)
            let info = await details
            guard repoFilesFor == repo else { return } //Another repository was picked meanwhile
            repoInfo = info
            repoFiles = HuggingFace.modelFiles(from: files)
            repoExtras = HuggingFace.extraFiles(from: files)
            if repoFiles.isEmpty && repoExtras.isEmpty { repoError = Self.NO_GGUF_FILES }
        }
        catch let failure as HFFailure
        {
            _ = await details
            guard repoFilesFor == repo else { return }
            repoError = failure.message
        }
        catch
        {
            _ = await details
        }
    }

    //Gated: only given to signed-in accounts
    func isGated(repo: String) -> Bool
    {
        if repoFilesFor == repo, repoInfo?.gated == true { return true }
        return searchResults.first { $0.id == repo }?.gated ?? false
    }

    func isDownloaded(repo: String, file: HFModelFile) -> Bool
    {
        library.location(of: file, repo: repo) != nil
    }

    func model(from repo: String, file: HFModelFile) -> LocalModel?
    {
        guard file.kind == .model, let first = library.location(of: file, repo: repo)?.first else { return nil }
        return models.first { $0.isAt(first) }
    }

    func fit(repo: String, file: HFModelFile) -> FileFit
    {
        var info: GGUFInfo?
        if let first = library.location(of: file, repo: repo)?.first
        {
            info = models.first { $0.isAt(first) }?.info
        }
        return DiscoverFit.fit(fileBytes: file.size, info: info, budget: budget, preferredContext: settings.preferredContext)
    }

    func downloadItem(repo: String, file: HFModelFile) -> DownloadItem?
    {
        downloads.first { $0.repo == repo && $0.fileID == file.id && $0.state != .cancelled }
    }

    @discardableResult
    func download(repo: String, file: HFModelFile) -> DownloadItem
    {
        if let existing = downloads.first(where: { $0.repo == repo && $0.fileID == file.id && $0.state != .cancelled && $0.state != .finished })
        {
            if existing.files != nil
            {
                existing.byCard = false
                existing.start()
                return existing
            }
            downloads.removeAll { $0.id == existing.id } //It never started, so ask again
        }
        let item: DownloadItem
        if isGated(repo: repo)
        {
            item = DownloadItem(refused: "This repository is gated: Hugging Face only gives its files to a signed-in account, and Localise has no sign-in.",
                                repo: repo, fileID: file.id, name: file.name)
        }
        else if let set = library.downloadSet(repo: repo, file: file)
        {
            item = DownloadItem(set: set)
        }
        else
        {
            item = DownloadItem(refused: "This file's listing is not one Localise can download: a part is missing or a name is not valid.",
                                repo: repo, fileID: file.id, name: file.name)
        }
        item.onFinished = { [weak self] in self?.rescanModels() }
        downloads.insert(item, at: 0)
        item.start()
        return item
    }

    var picks: [PickChoice] { ModelPicks.choose(for: budget, speed: engine == nil ? nil : memorySpeed) }

    func outlook(for model: LocalModel) -> RunOutlook?
    {
        guard let info = model.info.map({ remembering($0, id: model.id) }), let estimate = loadedModel?.modelID == model.id ? loadedModel?.estimate : estimate(for: model) else { return nil }
        var runs = RunOutlook(estimate, info: info, budget: budget, speed: engine == nil ? nil : memorySpeed)
        if runs.verdict == .tooBig, FitCalculator.plan(info: info, budget: budget).verdict != .tooBig { runs.verdict = .tooBigAsSet }
        return runs
    }

    func outlook(repo: String, file: HFModelFile) -> RunOutlook
    {
        if let model = model(from: repo, file: file), let runs = outlook(for: model) { return runs }
        return ModelPicks.outlook(repo: repo, fileName: file.name, bytes: file.size, budget: budget, speed: engine == nil ? nil : memorySpeed)
    }

    var downloadNames: [UUID: String]
    {
        Dictionary(zip(downloads.map(\.id), PickDownloads.names(downloads.map { ($0.repo, $0.fileID) }))) { first, _ in first }
    }

    func model(for pick: ModelPick) -> LocalModel?
    {
        models.first { pick.matches(repo: "\($0.publisher)/\($0.repository)", fileName: $0.fileName) }
    }

    var listedDownloads: [ListedDownload]
    {
        downloads.map
        { item in
            let there = item.state != .finished || item.files?.jobs.allSatisfy { FileManager.default.fileExists(atPath: $0.destination.path) } == true
            return ListedDownload(repo: item.repo, fileID: item.fileID, state: item.state, onDisk: there, byCard: item.byCard)
        }
    }

    func cancelDownload(of pick: ModelPick)
    {
        let others = PickDownloads.anotherSize(of: pick, among: (models + incompleteModels).map { ("\($0.publisher)/\($0.repository)", $0.fileName) })
        for item in PickDownloads.cancelled(pick, in: listedDownloads, othersOnDisk: others).map({ downloads[$0] }) { removeDownload(item) }
    }

    //Asks Hugging Face for the files first, the card's figures may be old. Returns what went wrong
    func fetch(_ pick: ModelPick) async -> String?
    {
        do
        {
            let files = try await HuggingFace.listFiles(repo: pick.repo)
            let listed = HuggingFace.modelFiles(from: files)
            guard let file = listed.first(where: { $0.id == pick.file }) else { return Self.gone(pick) }
            //The file may have grown too big for this Mac since
            guard DiscoverFit.fit(fileBytes: file.size, budget: budget).canRun else
            {
                return "\(pick.name) has changed on Hugging Face and is now \(ByteText.string(file.size)), too big for this Mac. Search for a smaller one."
            }
            if let pictures = PictureReaders.listed(for: file.name, among: HuggingFace.extraFiles(from: files), models: listed.map(\.name)),
               !isDownloaded(repo: pick.repo, file: pictures)
            {
                let byCard = downloadItem(repo: pick.repo, file: pictures)?.byCard ?? true
                download(repo: pick.repo, file: pictures).byCard = byCard
            }
            download(repo: pick.repo, file: file) //Last, so it is first in the list
            return nil
        }
        catch let failure as HFFailure
        {
            return failure.kind == .notFound || failure.kind == .needsAccount ? Self.gone(pick) : failure.message
        }
        catch { return nil }
    }

    private static func gone(_ pick: ModelPick) -> String
    {
        "Hugging Face no longer has this file of \(pick.name). Search for the model to see what there is now."
    }

    func removeDownload(_ item: DownloadItem)
    {
        downloads.removeAll { $0.id == item.id }
        guard item.state != .finished else { return }
        item.cancel()
        //Delete the files only once the download has let go of them
        Task
        {
            await item.files?.settle()
            rescanModels()
        }
    }

    func restoreDownloads()
    {
        for set in DownloadSet.restore(in: library.folder)
        {
            let item = DownloadItem(set: set)
            item.onFinished = { [weak self] in self?.rescanModels() }
            downloads.append(item)
        }
    }
}

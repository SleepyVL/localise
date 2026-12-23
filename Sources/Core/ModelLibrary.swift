import Foundation

//Goes by what is in the folder, so a model copied in by hand shows up too

enum ModelStatus: Equatable
{
    case ready
    case incomplete(String)
    case unreadable(String)
    case downloading
}

struct LocalModel: Equatable, Identifiable
{
    var url: URL //The only file, or the first part of a split model
    var publisher: String
    var repository: String
    var fileName: String
    var sizeBytes: UInt64
    var info: GGUFInfo?
    var parts: [URL] = []
    var partCount = 1
    var status = ModelStatus.ready
    var pictureReader: PictureReader?
    var added: Date?

    var id: String { "\(publisher)/\(repository)/\(fileName)" }
    var isSplit: Bool { partCount > 1 }
    var isReady: Bool { status == .ready }

    func isAt(_ file: URL) -> Bool { url.path == file.path || url.realLocation.path == file.realLocation.path }

    //The header is trusted over the file name, unless the name is a finer one of the same depth
    var quantisation: String
    {
        let named = HuggingFace.quantisation(of: fileName)
        let recorded = HuggingFace.quantisation(fileType: info?.fileType)
        if recorded.isEmpty { return named }
        if named.isEmpty { return recorded }
        return HuggingFace.bitDepth(of: named) == HuggingFace.bitDepth(of: recorded) ? named : recorded
    }

    var displayName: String
    {
        if let split = HuggingFace.splitPart(of: fileName) { return split.base }
        let base = (fileName as NSString).deletingPathExtension
        return base.isEmpty ? fileName : base
    }
}

enum LibraryError: LocalizedError, Equatable
{
    case outsideLibrary
    case alreadyInLibrary
    case alreadyImported
    case notAModel(String)
    case missingParts(String)
    case noSpace(String)

    var message: String
    {
        switch self
        {
        case .outsideLibrary: return "That file is not inside the models folder, so it was left alone."
        case .alreadyInLibrary: return "That file is already in the models folder."
        case .alreadyImported: return "A model with that name has already been imported."
        case .notAModel(let reason): return "That file cannot be imported. \(reason)"
        case .missingParts(let reason): return reason
        case .noSpace(let reason): return reason
        }
    }

    var errorDescription: String? { message }
}

enum ImportMode: Equatable
{
    case copy
    case move
}

final class ModelLibrary
{
    let folder: URL
    var moveToBin: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    var freeSpace: (URL) -> Int64? = DiskSpace.available

    private struct Remembered
    {
        var size: UInt64
        var modified: Date
        var info: GGUFInfo?
        var neededBytes: UInt64
        var problem: String?
    }
    private var remembered: [String: Remembered] = [:]
    private let lock = NSLock() //The folder is read in the background while models are deleted from the window

    init(folder: URL = AppInfo.modelsFolder)
    {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    //Security: the names come from the network, so each piece is cleaned
    func destination(repo: String, fileName: String) -> URL
    {
        var url = folder
        for piece in ModelPaths.safeFolders(repo) { url.appendPathComponent(piece, isDirectory: true) }
        return url.appendingPathComponent(ModelPaths.safeFileName(fileName))
    }

    func contains(_ url: URL) -> Bool
    {
        ModelPaths.isReallyInside(url, folder: folder)
    }

    func scan() -> [LocalModel]
    {
        scanAll().filter { $0.isReady }
    }

    //Never throws, a damaged file comes back as a problem
    private func examine(_ file: URL) -> Remembered
    {
        let size = ModelPaths.fileSize(file) ?? 0
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path)[.modificationDate] as? Date) ?? .distantPast
        if let known = locked({ remembered[file.path] }), known.size == size, known.modified == modified { return known }

        var result = Remembered(size: size, modified: modified, info: nil, neededBytes: 0, problem: nil)
        do
        {
            //This refuses anything damaged, so the reader below only gets a sound header
            let check = try ModelFileCheck.inspect(url: file, fileBytes: size)
            result.neededBytes = check.neededBytes
            result.info = try GGUF.read(url: file)
        }
        catch ModelFileCheck.Problem.notGGUF
        {
            result.problem = "It is not a GGUF file."
        }
        catch ModelFileCheck.Problem.damaged(let reason)
        {
            result.problem = reason
        }
        catch
        {
            result.problem = "Its header could not be read."
        }
        locked { remembered[file.path] = result }
        return result
    }

    private func locked<Value>(_ work: () -> Value) -> Value
    {
        lock.lock()
        defer { lock.unlock() }
        return work()
    }

    //A copy keeps its old creation date, so that is only the second choice
    private static func dateAdded(_ file: URL) -> Date?
    {
        let values = try? file.resourceValues(forKeys: [.addedToDirectoryDateKey, .creationDateKey])
        return values?.addedToDirectoryDate ?? values?.creationDate
    }

    func scanAll() -> [LocalModel]
    {
        let root = folder.realLocation //The folder may be a link to another disk
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var singles: [URL] = []
        var groups: [String: [Int: URL]] = [:]
        var beingFetched = Set<String>()
        var otherToolsPartials = Set<String>() //Files another download tool has marked as unfinished
        var projectors: [URL] = []

        for case let file as URL in walker
        {
            let name = file.lastPathComponent
            let lower = name.lowercased()
            if lower.hasSuffix(DownloadSet.NOTE_ENDING)
            {
                if let data = try? Data(contentsOf: file), let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data)
                {
                    for part in manifest.parts { beingFetched.insert(file.deletingLastPathComponent().appendingPathComponent(part.fileName).path) }
                }
                continue
            }
            if lower.hasSuffix(".gguf.aria2")
            {
                otherToolsPartials.insert(String(file.path.dropLast(".aria2".count)))
                continue
            }
            guard lower.hasSuffix(".gguf") else { continue }
            if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            let kind = HuggingFace.kind(ofPath: name)
            if kind == .projector { projectors.append(file) }
            if kind != .model { continue }
            if let split = HuggingFace.splitPart(of: name), split.total >= 1, split.total <= 999, split.part >= 1, split.part <= split.total
            {
                groups["\(file.deletingLastPathComponent().path)\n\(split.base)\n\(split.total)", default: [:]][split.part] = file
            }
            else
            {
                singles.append(file)
            }
        }

        var models: [LocalModel] = []
        for file in singles
        {
            models.append(model(first: file, present: [file], partCount: 1, missing: [], root: root,
                                beingFetched: beingFetched, otherToolsPartials: otherToolsPartials))
        }
        for (key, found) in groups
        {
            let pieces = key.components(separatedBy: "\n")
            let total = Int(pieces[2]) ?? 1
            let folder = URL(fileURLWithPath: pieces[0], isDirectory: true)
            let first = found[1] ?? folder.appendingPathComponent(String(format: "%@-%05d-of-%05d.gguf", pieces[1], 1, total))
            let missing = (1...total).filter { found[$0] == nil }
            let present = found.keys.sorted().compactMap { found[$0] }
            models.append(model(first: first, present: present, partCount: total, missing: missing, root: root,
                                beingFetched: beingFetched, otherToolsPartials: otherToolsPartials))
        }
        attachPictureReaders(projectors.filter { !beingFetched.contains($0.path) && !otherToolsPartials.contains($0.path) }, to: &models, root: root)
        return models.sorted { $0.id.lowercased() == $1.id.lowercased() ? $0.url.path < $1.url.path : $0.id.lowercased() < $1.id.lowercased() }
    }

    //Looks in the model's own folder first, then in its repository's folder
    private func attachPictureReaders(_ files: [URL], to models: inout [LocalModel], root: URL)
    {
        var readers: [String: [PictureReader]] = [:]
        for file in files
        {
            let examined = examine(file)
            guard examined.problem == nil, let info = examined.info, examined.neededBytes <= examined.size,
                  let reader = PictureReader(url: file, sizeBytes: examined.size, info: info) else { continue }
            readers[file.deletingLastPathComponent().path, default: []].append(reader)
        }
        if readers.isEmpty { return }
        for index in models.indices
        {
            let home = models[index].url.deletingLastPathComponent()
            let depth = root.pathComponents.count
            let above = home.pathComponents.count > depth + 2 ? home.pathComponents[(depth)..<(depth + 2)].reduce(root) { $0.appendingPathComponent($1) } : nil
            for folder in [home, above].compactMap({ $0 })
            {
                guard let found = readers[folder.path] else { continue }
                let beside = models.filter { $0.url.path.hasPrefix(folder.path + "/") }.map(\.fileName)
                guard let reader = PictureReaders.reader(for: models[index].fileName, embeddingLength: models[index].info?.embeddingLength ?? 0,
                                                         among: found, others: beside) else { continue }
                models[index].pictureReader = reader
                break
            }
        }
    }

    private func model(first: URL, present: [URL], partCount: Int, missing: [Int], root: URL,
                       beingFetched: Set<String>, otherToolsPartials: Set<String>) -> LocalModel
    {
        let relative = Array(first.pathComponents.dropFirst(root.pathComponents.count))
        let publisher = relative.count >= 3 ? relative[0] : "local"
        let repository = relative.count >= 3 ? relative[1..<(relative.count - 1)].joined(separator: "/")
                                             : (relative.count == 2 ? relative[0] : "models")
        var size: UInt64 = 0
        var status = ModelStatus.ready
        var info: GGUFInfo?
        var cutShort: [String] = []
        var deadLinks = 0

        for (index, part) in present.enumerated()
        {
            guard let bytes = ModelPaths.fileSize(part) else
            {
                deadLinks += 1 //A link to a file that has gone, such as on a disk that is not plugged in
                continue
            }
            size += bytes
            let examined = examine(part)
            if part == first
            {
                info = examined.info
                if let problem = examined.problem { status = .unreadable(problem) }
            }
            if examined.problem == nil, examined.neededBytes > bytes
            {
                cutShort.append(partCount > 1 ? "part \(HuggingFace.splitPart(of: part.lastPathComponent)?.part ?? index + 1)" : "the file")
            }
        }

        if status == .ready
        {
            if deadLinks > 0
            {
                status = .incomplete("It is a link to a file that cannot be found. Is its disk plugged in?")
            }
            else if !missing.isEmpty
            {
                let list = missing.map(String.init).joined(separator: ", ")
                status = .incomplete(missing.count == 1 ? "Part \(list) of \(partCount) is missing." : "Parts \(list) of \(partCount) are missing.")
            }
            else if !cutShort.isEmpty
            {
                status = .incomplete("It looks half-downloaded: \(cutShort.joined(separator: " and ")) is shorter than its header says it should be.")
            }
            else if present.contains(where: { otherToolsPartials.contains($0.path) })
            {
                status = .incomplete("Another download tool is still fetching it.")
            }
        }
        if present.contains(where: { beingFetched.contains($0.path) }) || beingFetched.contains(first.path) { status = .downloading }

        //The size of every part together, with links followed
        info?.fileBytes = size
        return LocalModel(url: first, publisher: publisher, repository: repository, fileName: first.lastPathComponent,
                          sizeBytes: size, info: info, parts: present, partCount: partCount, status: status, added: Self.dateAdded(first))
    }

    func filesToDelete(for model: LocalModel) -> [URL]
    {
        var files = model.parts
        if files.isEmpty { files = [model.url] }
        if let split = HuggingFace.splitPart(of: model.fileName)
        {
            for part in Self.splitParts(firstPart: model.url, base: split.base, total: split.total)
            {
                if !files.contains(part), (try? FileManager.default.attributesOfItem(atPath: part.path)) != nil { files.append(part) }
            }
        }
        var leftovers: [URL] = []
        for file in Self.splitPartsOrSelf(model)
        {
            for ending in ["part", "part.json"]
            {
                let leftover = file.appendingPathExtension(ending)
                if FileManager.default.fileExists(atPath: leftover.path) { leftovers.append(leftover) }
            }
        }
        //The picture reader is kept if another model still needs it
        if let reader = model.pictureReader, !scanAll().contains(where: { $0.id != model.id && $0.pictureReader?.url == reader.url }) { leftovers.append(reader.url) }
        return files + leftovers
    }

    private static func splitPartsOrSelf(_ model: LocalModel) -> [URL]
    {
        guard let split = HuggingFace.splitPart(of: model.fileName) else { return [model.url] }
        return splitParts(firstPart: model.url, base: split.base, total: split.total)
    }

    static func splitParts(firstPart: URL, base: String, total: Int) -> [URL]
    {
        let folder = firstPart.deletingLastPathComponent()
        return (1...max(min(total, 999), 1)).map { folder.appendingPathComponent(String(format: "%@-%05d-of-%05d.gguf", base, $0, total)) }
    }

    static func splitSize(firstPart: URL, base: String, total: Int) -> UInt64
    {
        splitParts(firstPart: firstPart, base: base, total: total).reduce(UInt64(0)) { $0 + (ModelPaths.fileSize($1) ?? 0) }
    }

    //Nothing outside the models folder is ever deleted
    func delete(_ model: LocalModel, toBin: Bool = false) throws
    {
        let files = filesToDelete(for: model)
        //Check everything before removing anything
        for file in files where !contains(file) { throw LibraryError.outsideLibrary }
        var firstError: Error?
        for file in files
        {
            do
            {
                //Only the link is removed, never the file it points at
                if toBin { try moveToBin(file) }
                else { try FileManager.default.removeItem(at: file) }
                locked { _ = remembered.removeValue(forKey: file.path) }
            }
            catch
            {
                if firstError == nil { firstError = error }
            }
        }
        ModelPaths.removeEmptyFolders(from: model.url.deletingLastPathComponent(), upTo: folder)
        if let firstError { throw firstError }
    }

    static func filesOfModel(at source: URL) throws -> [URL]
    {
        guard let split = HuggingFace.splitPart(of: source.lastPathComponent) else { return [source] }
        let parts = splitParts(firstPart: source, base: split.base, total: split.total)
        let missing = parts.enumerated().filter { ModelPaths.fileSize($0.element) == nil }.map { String($0.offset + 1) }
        if !missing.isEmpty
        {
            let list = missing.joined(separator: ", ")
            throw LibraryError.missingParts(missing.count == 1
                ? "This model is split into \(split.total) files and part \(list) is not beside the one you chose."
                : "This model is split into \(split.total) files and parts \(list) are not beside the one you chose.")
        }
        return parts
    }

    //Choosing one part of a split model brings in every part
    @discardableResult
    func importFile(_ chosen: URL, mode: ImportMode = .copy) throws -> URL
    {
        let manager = FileManager.default
        let source = chosen.realLocation //A link is followed, so the model is brought in and not the link
        if contains(source) || contains(chosen) { throw LibraryError.alreadyInLibrary }
        let files = try Self.filesOfModel(at: source)

        var total: UInt64 = 0
        for (index, file) in files.enumerated()
        {
            guard let size = ModelPaths.fileSize(file) else { throw LibraryError.notAModel("It could not be read.") }
            total += size
            do
            {
                let check = try ModelFileCheck.inspect(url: file, fileBytes: size)
                if index == 0 { _ = try GGUF.read(url: file) }
                if check.neededBytes > size
                {
                    throw LibraryError.notAModel("It is shorter than its header says it should be, so it looks half-downloaded.")
                }
            }
            catch let error as LibraryError { throw error }
            catch ModelFileCheck.Problem.damaged(let reason) { throw LibraryError.notAModel(reason) }
            catch { throw LibraryError.notAModel("It does not look like a GGUF model.") }
        }

        let firstName = files[0].lastPathComponent
        let stem = HuggingFace.splitPart(of: firstName)?.base ?? (firstName as NSString).deletingPathExtension
        let targets = files.map { destination(repo: "imported/" + stem, fileName: $0.lastPathComponent) }
        for target in targets
        {
            guard contains(target) else { throw LibraryError.outsideLibrary }
            if (try? manager.attributesOfItem(atPath: target.path)) != nil { throw LibraryError.alreadyImported }
        }
        let targetFolder = targets[0].deletingLastPathComponent()

        //A copy on the same disk shares its storage, so only another disk needs the room
        let sourceVolume = try? files[0].resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        let targetVolume = try? folder.realLocation.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject
        if sourceVolume == nil || targetVolume == nil || sourceVolume != targetVolume,
           let problem = DiskSpace.shortfall(needed: Int64(clamping: total), at: folder, free: freeSpace)
        {
            throw LibraryError.noSpace(problem)
        }

        try manager.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        var done: [(from: URL, to: URL)] = []
        do
        {
            for (file, target) in zip(files, targets)
            {
                if mode == .move { try manager.moveItem(at: file, to: target) }
                else { try manager.copyItem(at: file, to: target) }
                done.append((file, target))
            }
        }
        catch
        {
            //All or nothing, so files already moved are put back
            for pair in done.reversed()
            {
                if mode == .move { try? manager.moveItem(at: pair.to, to: pair.from) }
                else { try? manager.removeItem(at: pair.to) }
            }
            if let failed = targets.dropFirst(done.count).first, mode == .copy { try? manager.removeItem(at: failed) }
            ModelPaths.removeEmptyFolders(from: targetFolder, upTo: folder)
            throw error
        }
        return targets[0]
    }

    func location(of file: HFModelFile, repo: String) -> [URL]?
    {
        for place in Set([file.localRepo(repo), repo]).sorted(by: { $0.count > $1.count })
        {
            let urls = file.parts.map { destination(repo: place, fileName: $0.path) }
            let whole = zip(file.parts, urls).allSatisfy
            { part, url in
                guard let size = ModelPaths.fileSize(url) else { return false }
                return part.size == 0 || size == part.size
            }
            if whole, !urls.isEmpty { return urls }
        }
        return nil
    }

    func downloadSet(repo: String, file: HFModelFile, host: String = HuggingFace.HOST, retryDelays: [Double]? = nil) -> DownloadSet?
    {
        guard HuggingFace.isValidRepo(repo), HuggingFace.isWhole(file) else { return nil }
        //Parts already fetched by hand are used, not fetched again
        var place = file.localRepo(repo)
        if place != repo, file.parts.contains(where: { part in ModelPaths.fileSize(destination(repo: repo, fileName: part.path)) == part.size })
        {
            place = repo
        }
        let parts = file.parts.map
        { part in
            DownloadPart(url: HuggingFace.downloadURL(repo: repo, path: part.path, host: host).absoluteString,
                         fileName: ModelPaths.safeFileName(part.path), size: Int64(clamping: part.size), sha256: part.sha256)
        }
        let manifest = DownloadManifest(repo: repo, fileID: file.id, name: file.name, parts: parts)
        let target = destination(repo: place, fileName: parts[0].fileName).deletingLastPathComponent()
        return DownloadSet(manifest: manifest, folder: target, root: folder, retryDelays: retryDelays)
    }
}

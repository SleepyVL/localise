import Foundation

//Every part of a split model as one download, with a note on disk so it can carry on after a restart

struct DownloadPart: Codable, Equatable
{
    var url: String
    var fileName: String
    var size: Int64
    var sha256: String?
}

struct DownloadManifest: Codable, Equatable
{
    var repo: String
    var fileID: String
    var name: String
    var parts: [DownloadPart]
}

final class DownloadSet: Identifiable
{
    static let NOTE_ENDING = ".download.json"

    let id = UUID()
    let manifest: DownloadManifest
    let folder: URL
    let root: URL? //Lets a cancel tidy away empty folders
    let jobs: [DownloadJob]
    var freeSpace: (URL) -> Int64? = DiskSpace.available
    var onChange: (() -> Void)?

    private let lock = NSLock()
    private var lockedState: DownloadState = .waiting
    private var lastSpeed: Double = 0
    private var task: Task<Void, Never>?

    var noteURL: URL { folder.appendingPathComponent(ModelPaths.safeFileName(manifest.name) + DownloadSet.NOTE_ENDING) }

    //nil when a part's address or name is not one this app would write
    init?(manifest: DownloadManifest, folder: URL, root: URL? = nil, retryDelays: [Double]? = nil)
    {
        guard !manifest.parts.isEmpty else { return nil }
        var jobs: [DownloadJob] = []
        var names = Set<String>()
        for part in manifest.parts
        {
            guard let url = URL(string: part.url), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return nil }
            //Only a plain file directly inside the set's own folder
            let name = ModelPaths.safeFileName(part.fileName)
            guard name == part.fileName, names.insert(name.lowercased()).inserted else { return nil }
            let destination = folder.appendingPathComponent(name)
            if let root, !ModelPaths.isReallyInside(destination, folder: root) { return nil }
            let job = DownloadJob(url: url, destination: destination, expectedBytes: part.size, expectedSHA256: part.sha256)
            if let retryDelays { job.retryDelays = retryDelays }
            jobs.append(job)
        }
        self.manifest = manifest
        self.folder = folder
        self.root = root
        self.jobs = jobs
        if jobs.allSatisfy({ $0.state == .finished }) { lockedState = .finished }
        else if jobs.contains(where: { $0.state == .finished || $0.state == .paused }) { lockedState = .paused }
        for job in jobs
        {
            job.onChange = { [weak self] in self?.onChange?() }
        }
    }

    var state: DownloadState
    {
        lock.lock()
        let mine = lockedState
        lock.unlock()
        if mine == .downloading, jobs.contains(where: { $0.state == .checking }) { return .checking }
        return mine
    }

    var receivedBytes: Int64 { jobs.reduce(0) { $0 + $1.receivedBytes } }
    var totalBytes: Int64
    {
        zip(manifest.parts, jobs).reduce(0) { $0 + ($1.0.size > 0 ? $1.0.size : $1.1.totalBytes) }
    }
    var fraction: Double
    {
        let total = totalBytes
        return total > 0 ? min(1, Double(receivedBytes) / Double(total)) : 0
    }

    var bytesPerSecond: Double
    {
        guard state == .downloading else { return 0 }
        let now = jobs.first { $0.state == .downloading }?.bytesPerSecond ?? 0
        lock.lock()
        defer { lock.unlock() }
        if now > 0 { lastSpeed = now }
        return lastSpeed
    }

    var currentPart: Int
    {
        (jobs.firstIndex { $0.state != .finished } ?? (jobs.count - 1)) + 1
    }

    var note: String? { jobs.first { $0.state.isActive }?.note }

    var remainingBytes: Int64
    {
        zip(manifest.parts, jobs).reduce(0)
        { sum, pair in
            pair.1.state == .finished ? sum : sum + max(0, pair.0.size - pair.1.receivedBytes)
        }
    }

    private func set(_ newState: DownloadState)
    {
        lock.lock()
        lockedState = newState
        lock.unlock()
        onChange?()
    }

    func start()
    {
        lock.lock()
        guard lockedState != .downloading, lockedState != .finished else
        {
            lock.unlock()
            return
        }
        if let problem = DiskSpace.shortfall(needed: remainingBytes, at: folder, free: freeSpace)
        {
            lockedState = .failed(problem)
            lock.unlock()
            onChange?()
            return
        }
        lockedState = .downloading
        //A pause or cancel may still be letting go of a file
        let previous = task
        task = Task { [weak self] in
            await previous?.value
            await self?.run()
        }
        lock.unlock()
        onChange?()
    }

    private func run() async
    {
        if Task.isCancelled { return }
        do
        {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(manifest).write(to: noteURL, options: .atomic)
        }
        catch
        {
            set(.failed("The models folder could not be written to: \(error.localizedDescription)"))
            return
        }
        for (index, job) in jobs.enumerated()
        {
            if job.state == .finished { continue }
            if Task.isCancelled { return }
            await job.run()
            if Task.isCancelled { return } //Whoever paused or cancelled has already set the state
            switch job.state
            {
            case .finished:
                continue
            case .failed(let reason):
                set(.failed(jobs.count > 1 ? "Part \(index + 1) of \(jobs.count): \(reason)" : reason))
                return
            default:
                set(.paused)
                return
            }
        }
        //Only counts as downloaded once every part is checked
        try? FileManager.default.removeItem(at: noteURL)
        set(.finished)
    }

    func pause()
    {
        lock.lock()
        guard lockedState == .downloading else
        {
            lock.unlock()
            return
        }
        lockedState = .paused
        let running = task
        lock.unlock()
        running?.cancel()
        onChange?()
    }

    func cancel()
    {
        lock.lock()
        let running = task
        lockedState = .cancelled
        task = Task { [weak self] in
            await running?.value //Nothing is deleted until the writer has let go
            self?.removeFiles()
        }
        lock.unlock()
        running?.cancel()
        onChange?()
    }

    func settle() async
    {
        await lock.withLock { task }?.value
    }

    private func removeFiles()
    {
        for job in jobs { job.discard(includingFinished: true) }
        try? FileManager.default.removeItem(at: noteURL)
        if let root { ModelPaths.removeEmptyFolders(from: folder, upTo: root) }
        onChange?()
    }

    static func restore(in root: URL, retryDelays: [Double]? = nil) -> [DownloadSet]
    {
        let top = root.realLocation
        guard let walker = FileManager.default.enumerator(at: top, includingPropertiesForKeys: nil) else { return [] }
        var notes: [URL] = []
        var partials: [URL] = []
        for case let file as URL in walker
        {
            if file.lastPathComponent.hasSuffix(NOTE_ENDING) { notes.append(file) }
            else if file.lastPathComponent.hasSuffix(".part.json") { partials.append(file) }
        }

        var sets: [DownloadSet] = []
        var covered = Set<String>()
        for note in notes.sorted(by: { $0.path < $1.path })
        {
            let folder = note.deletingLastPathComponent()
            guard let data = try? Data(contentsOf: note), let manifest = try? JSONDecoder().decode(DownloadManifest.self, from: data),
                  let set = DownloadSet(manifest: manifest, folder: folder, root: top, retryDelays: retryDelays),
                  set.noteURL.lastPathComponent == note.lastPathComponent else { continue }
            for job in set.jobs { covered.insert(job.destination.path) }
            if set.state == .finished
            {
                try? FileManager.default.removeItem(at: note) //Every part is there, so the note is not needed
                continue
            }
            set.lock.lock()
            set.lockedState = .paused
            set.lock.unlock()
            sets.append(set)
        }

        //Partial files from before the notes existed
        for partial in partials.sorted(by: { $0.path < $1.path })
        {
            let destination = URL(fileURLWithPath: String(partial.path.dropLast(".part.json".count)))
            guard !covered.contains(destination.path), FileManager.default.fileExists(atPath: destination.path + ".part"),
                  let data = try? Data(contentsOf: partial), let info = try? JSONDecoder().decode(PartialInfo.self, from: data) else { continue }
            let folder = destination.deletingLastPathComponent()
            let repo = folder.pathComponents.dropFirst(top.pathComponents.count).joined(separator: "/")
            let part = DownloadPart(url: info.url, fileName: destination.lastPathComponent, size: info.total, sha256: nil)
            let manifest = DownloadManifest(repo: repo, fileID: destination.lastPathComponent, name: destination.lastPathComponent, parts: [part])
            if let set = DownloadSet(manifest: manifest, folder: folder, root: top, retryDelays: retryDelays) { sets.append(set) }
        }
        return sets
    }
}

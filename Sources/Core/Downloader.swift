import Foundation

//Keeps a ".part" file so a download can carry on, and only gives the real name once it is checked

struct PartialInfo: Codable, Equatable
{
    var url: String
    var etag: String?
    var total: Int64
    var sum: RunningSHA256.Saved? //The sum so far, so a resume does not read the file again
}

enum ResumeDecision: Equatable
{
    case append(total: Int64)
    case restart(total: Int64)
    case complete
    case startAgain //The server sent a different part of the file from the one asked for
    case retryLater(String, after: Double?)
    case failed(String)
}

enum DownloadPlanner
{
    static func request(url: URL, existingBytes: Int64, etag: String?) -> URLRequest
    {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        //Compressed replies cannot be resumed by byte position
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if existingBytes > 0
        {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
            //Only resume if the file has not changed, a weak etag ("W/...") is not allowed here
            if let etag, !etag.isEmpty, !etag.hasPrefix("W/") { request.setValue(etag, forHTTPHeaderField: "If-Range") }
        }
        return request
    }

    //Reads "bytes 100-999/1000" and returns the 1000
    static func totalFromContentRange(_ header: String?) -> Int64?
    {
        guard let header, let slash = header.lastIndex(of: "/") else { return nil }
        return Int64(header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces))
    }

    //Reads "bytes 100-999/1000" and returns the 100
    static func startFromContentRange(_ header: String?) -> Int64?
    {
        guard let header, let dash = header.firstIndex(of: "-") else { return nil }
        let front = header[..<dash].trimmingCharacters(in: .whitespaces)
        guard let space = front.lastIndex(of: " ") else { return Int64(front) }
        return Int64(front[front.index(after: space)...])
    }

    //Hugging Face sends "api";r=0;t=42 where t is the seconds to wait
    static func waitSeconds(retryAfter: String?, rateLimit: String?) -> Double?
    {
        if let retryAfter
        {
            let text = retryAfter.trimmingCharacters(in: .whitespaces)
            if let seconds = Double(text), seconds >= 0 { return seconds }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            if let date = formatter.date(from: text) { return max(0, date.timeIntervalSinceNow) }
        }
        if let rateLimit
        {
            for piece in rateLimit.split(separator: ";")
            {
                let trimmed = piece.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("t="), let seconds = Double(trimmed.dropFirst(2)) { return seconds }
            }
        }
        return nil
    }

    static func interpret(status: Int, contentLength: Int64, contentRange: String?, existingBytes: Int64,
                          wait: Double? = nil) -> ResumeDecision
    {
        switch status
        {
        case 206:
            if let start = startFromContentRange(contentRange), start != existingBytes { return .startAgain }
            let total = totalFromContentRange(contentRange) ?? (existingBytes + max(contentLength, 0))
            return .append(total: total)
        case 200:
            return .restart(total: contentLength)
        case 416:
            //We asked to start past the end, so the file may already be all there
            if let total = totalFromContentRange(contentRange), total == existingBytes { return .complete }
            return .startAgain
        case 401, 403:
            return .failed("This model needs a Hugging Face account, so it cannot be downloaded here.")
        case 404:
            return .failed("The file was not found on the server.")
        case 429:
            return .retryLater("The server is limiting downloads from this network.", after: wait)
        case 408, 500...599:
            return .retryLater("The server is having trouble (HTTP \(status)).", after: wait)
        default:
            return .failed("The server answered with HTTP \(status).")
        }
    }

    static func describe(_ error: Error) -> String
    {
        guard let failure = error as? URLError else { return error.localizedDescription }
        switch failure.code
        {
        case .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff:
            return "There is no internet connection."
        case .timedOut:
            return "The server stopped sending."
        case .networkConnectionLost:
            return "The connection dropped."
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost:
            return "The server could not be reached."
        default:
            return failure.localizedDescription
        }
    }
}

enum DownloadState: Equatable
{
    case waiting
    case downloading
    case checking
    case paused
    case finished
    case failed(String)
    case cancelled

    var isActive: Bool { self == .downloading || self == .checking }

    var isStopped: Bool
    {
        switch self
        {
        case .waiting, .paused, .failed: return true
        case .downloading, .checking, .finished, .cancelled: return false
        }
    }
}

enum DiskSpace
{
    static let MARGIN: Int64 = 256 * 1024 * 1024 //Never fill the disk completely

    static func available(at folder: URL) -> Int64?
    {
        //The folder may not exist yet, so ask about the nearest one that does
        var existing = folder
        while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path)
        {
            existing = existing.deletingLastPathComponent()
        }
        let values = try? existing.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    static func shortfall(needed: Int64, at folder: URL, free: (URL) -> Int64? = DiskSpace.available) -> String?
    {
        guard needed > 0, let available = free(folder) else { return nil }
        if available >= needed + MARGIN { return nil }
        if available < needed
        {
            return "Not enough disk space: this needs \(ByteText.string(needed)) more and the disk has \(ByteText.string(available)) free."
        }
        return "Not enough disk space: this needs \(ByteText.string(needed)) more and the disk has only \(ByteText.string(available)) free. Localise keeps \(ByteText.string(MARGIN)) of the disk clear."
    }
}

//Each piece is dealt with before the next, so nothing piles up in memory on a slow disk
final class Transfer: NSObject, URLSessionDataDelegate
{
    static let STALL_SECONDS: TimeInterval = 60

    private let request: URLRequest
    private let onResponse: (HTTPURLResponse) -> Bool //Return false to stop
    private let onData: (Data) -> Bool
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Error?, Never>?
    private var task: URLSessionDataTask?
    private var cancelled = false

    init(_ request: URLRequest, onResponse: @escaping (HTTPURLResponse) -> Bool, onData: @escaping (Data) -> Bool)
    {
        self.request = request
        self.onResponse = onResponse
        self.onData = onData
    }

    func run() async -> Error?
    {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Transfer.STALL_SECONDS
        configuration.timeoutIntervalForResource = 7 * 24 * 3600 //A big model on a slow line can take days
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)

        return await withTaskCancellationHandler
        {
            await withCheckedContinuation
            { (continuation: CheckedContinuation<Error?, Never>) in
                lock.lock()
                self.continuation = continuation
                let task = session.dataTask(with: request)
                self.task = task
                let alreadyCancelled = cancelled
                lock.unlock()
                task.resume()
                if alreadyCancelled { task.cancel() } //The stop came before the task existed
            }
        }
        onCancel:
        {
            lock.lock()
            cancelled = true
            let task = self.task
            lock.unlock()
            task?.cancel()
        }
    }

    //Hugging Face redirects every download, so the Range headers must be carried across
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping (URLRequest?) -> Void)
    {
        guard let scheme = newRequest.url?.scheme?.lowercased(), scheme == "https" || scheme == "http" else
        {
            completionHandler(nil)
            return
        }
        var next = newRequest
        for header in ["Range", "If-Range", "Accept-Encoding"]
        {
            if next.value(forHTTPHeaderField: header) == nil, let value = request.value(forHTTPHeaderField: header)
            {
                next.setValue(value, forHTTPHeaderField: header)
            }
        }
        completionHandler(next)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    {
        guard let http = response as? HTTPURLResponse else
        {
            completionHandler(.cancel)
            return
        }
        completionHandler(onResponse(http) ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data)
    {
        if !onData(data) { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?)
    {
        lock.lock()
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(returning: error)
        session.finishTasksAndInvalidate()
    }
}

final class DownloadJob: Identifiable
{
    static let RETRY_DELAYS: [Double] = [2, 5, 15, 30, 60] //Seconds
    static let LONGEST_WAIT: Double = 120
    static let CHECKPOINT_BYTES: Int64 = 64 * 1024 * 1024 //How often the running sum is saved

    let id = UUID()
    let url: URL
    let destination: URL
    let expectedBytes: Int64?
    let expectedSHA256: String?
    var retryDelays = DownloadJob.RETRY_DELAYS
    var partURL: URL { destination.appendingPathExtension("part") }
    var infoURL: URL { destination.appendingPathExtension("part.json") }
    var onChange: (() -> Void)?

    //Read by the window while a background task changes them, so only use them with the lock
    private let lock = NSLock()
    private var lockedState: DownloadState = .waiting
    private var lockedReceived: Int64 = 0
    private var lockedTotal: Int64 = 0
    private var lockedSpeed: Double = 0
    private var lockedNote: String?
    private var task: Task<Void, Never>?

    var state: DownloadState { lock.lock(); defer { lock.unlock() }; return lockedState }
    var receivedBytes: Int64 { lock.lock(); defer { lock.unlock() }; return lockedReceived }
    var totalBytes: Int64 { lock.lock(); defer { lock.unlock() }; return lockedTotal }
    var bytesPerSecond: Double { lock.lock(); defer { lock.unlock() }; return lockedSpeed }
    var note: String? { lock.lock(); defer { lock.unlock() }; return lockedNote }

    init(url: URL, destination: URL, expectedBytes: Int64? = nil, expectedSHA256: String? = nil)
    {
        self.url = url
        self.destination = destination
        self.expectedBytes = (expectedBytes ?? 0) > 0 ? expectedBytes : nil
        self.expectedSHA256 = expectedSHA256.flatMap { $0.isEmpty ? nil : $0.lowercased() }
        lockedTotal = self.expectedBytes ?? 0
        let manager = FileManager.default
        let partSize = Self.size(of: partURL)
        if partSize == nil, let size = Self.size(of: destination), self.expectedBytes == nil || self.expectedBytes == size
        {
            lockedReceived = size
            lockedTotal = size
            lockedState = .finished
        }
        else if let partSize
        {
            lockedReceived = partSize
            if lockedTotal == 0 { lockedTotal = savedInfo()?.total ?? 0 }
            lockedState = .paused
        }
        else if manager.fileExists(atPath: infoURL.path)
        {
            try? manager.removeItem(at: infoURL)
        }
    }

    var fraction: Double
    {
        let total = totalBytes
        return total > 0 ? min(1, Double(receivedBytes) / Double(total)) : 0
    }

    private static func size(of url: URL) -> Int64?
    {
        ModelPaths.fileSize(url).map { Int64($0) }
    }

    private func savedInfo() -> PartialInfo?
    {
        guard let data = try? Data(contentsOf: infoURL) else { return nil }
        return try? JSONDecoder().decode(PartialInfo.self, from: data)
    }

    private func set(_ newState: DownloadState)
    {
        lock.lock()
        lockedState = newState
        if !newState.isActive
        {
            lockedSpeed = 0
            lockedNote = nil
        }
        lock.unlock()
        onChange?()
    }

    private func setNote(_ text: String?)
    {
        lock.lock()
        lockedNote = text
        lock.unlock()
        onChange?()
    }

    func start()
    {
        lock.lock()
        guard !lockedState.isActive, lockedState != .finished else
        {
            lock.unlock()
            return
        }
        lockedState = .downloading
        //The last run must end first, or two writers could add to the same file
        let previous = task
        task = Task { [weak self] in
            await previous?.value
            await self?.run()
        }
        lock.unlock()
        onChange?()
    }

    func pause()
    {
        lock.lock()
        let running = task
        let wasActive = lockedState.isActive
        lock.unlock()
        running?.cancel()
        if wasActive { set(.paused) }
    }

    func cancel()
    {
        lock.lock()
        let running = task
        lockedState = .cancelled
        lockedReceived = 0
        task = Task { [weak self] in
            await running?.value //Nothing is deleted until the writer has let go
            self?.discard()
        }
        lock.unlock()
        running?.cancel()
        onChange?()
    }

    func settle() async
    {
        await lock.withLock { task }?.value
    }

    func discard(includingFinished: Bool = false)
    {
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: infoURL)
        if includingFinished { try? FileManager.default.removeItem(at: destination) }
        lock.lock()
        lockedState = .cancelled
        lockedReceived = 0
        lockedSpeed = 0
        lockedNote = nil
        lock.unlock()
        onChange?()
    }

    private enum Outcome
    {
        case finished
        case stopped
        case again
        case retry(String, after: Double?)
        case failed(String)
    }

    //Only one side uses this at a time, the job waits while the bytes come in
    private final class Attempt
    {
        var decision: ResumeDecision?
        var handle: FileHandle?
        var hash: RunningSHA256?
        var hashWasRestored = false
        var writeError: Error?
        var problem: String?
        var etag: String?
        var existing: Int64 = 0
        var sinceCheckpoint: Int64 = 0
        var windowStart = Date()
        var windowBytes: Int64 = 0
        var lastReport = Date.distantPast
    }

    func run() async
    {
        if state == .finished { return }
        if Task.isCancelled { return }
        set(.downloading)
        var tries = 0
        var freshStarts = 0
        while true
        {
            let before = receivedBytes
            let outcome = await attempt()
            if Task.isCancelled
            {
                if state.isActive { set(.paused) }
                return
            }
            switch outcome
            {
            case .finished:
                set(.finished)
                return
            case .stopped:
                if state.isActive { set(.paused) }
                return
            case .failed(let reason):
                set(.failed(reason))
                return
            case .again:
                freshStarts += 1
                if freshStarts > 2
                {
                    set(.failed("The server keeps sending the wrong part of the file."))
                    return
                }
            case .retry(let reason, let wait):
                if receivedBytes > before { tries = 0 } //It got somewhere, so start counting the bad tries again
                if let wait, wait > DownloadJob.LONGEST_WAIT
                {
                    set(.failed("\(reason) Try again in about \(Int((wait / 60).rounded(.up))) minutes. What was downloaded is kept."))
                    return
                }
                guard tries < retryDelays.count else
                {
                    set(.failed("\(reason) What was downloaded is kept, so it can be resumed."))
                    return
                }
                let delay = max(retryDelays[tries], wait ?? 0)
                tries += 1
                setNote("\(reason) Trying again in \(Int(delay.rounded(.up))) s.")
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                if Task.isCancelled
                {
                    if state.isActive { set(.paused) }
                    return
                }
                setNote(nil)
                if state == .checking || state == .downloading { set(.downloading) }
            }
        }
    }

    private func resetPartial()
    {
        try? FileManager.default.removeItem(at: partURL)
        try? FileManager.default.removeItem(at: infoURL)
        lock.lock()
        lockedReceived = 0
        lock.unlock()
    }

    private func saveInfo(_ attempt: Attempt, total: Int64)
    {
        var info = PartialInfo(url: url.absoluteString, etag: attempt.etag, total: total)
        info.sum = attempt.hash?.saved
        try? JSONEncoder().encode(info).write(to: infoURL, options: .atomic)
        attempt.sinceCheckpoint = 0
    }

    private func attempt() async -> Outcome
    {
        let manager = FileManager.default
        do
        {
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        catch
        {
            return .failed("The models folder could not be written to: \(error.localizedDescription)")
        }

        let attempt = Attempt()
        var existing = Self.size(of: partURL) ?? 0
        var info = savedInfo()
        if existing > 0, info?.url != url.absoluteString
        {
            //The partial file belongs to something else, so do not build on it
            resetPartial()
            existing = 0
            info = nil
        }
        if let expectedBytes, existing > expectedBytes
        {
            resetPartial() //Longer than the whole file, so it is not this file
            existing = 0
            info = nil
        }
        attempt.etag = info?.etag
        lock.withLock { lockedReceived = existing }

        if expectedSHA256 != nil
        {
            var hash = RunningSHA256()
            if existing > 0, let saved = info?.sum, saved.byteCount <= existing, let restored = RunningSHA256(saved)
            {
                hash = restored
                attempt.hashWasRestored = true
            }
            if hash.byteCount < existing
            {
                //Reads only the bytes written after the sum was last saved
                set(.checking)
                do
                {
                    let finished = try hash.update(fromFile: partURL, from: hash.byteCount, to: existing, shouldStop: { Task.isCancelled })
                    if !finished { return .stopped }
                }
                catch
                {
                    return .failed("The partial download could not be read: \(error.localizedDescription)")
                }
                set(.downloading)
            }
            attempt.hash = hash
        }

        let alreadyWhole = expectedBytes != nil && existing == expectedBytes
        if !alreadyWhole
        {
            attempt.existing = existing
            let request = DownloadPlanner.request(url: url, existingBytes: existing, etag: info?.etag)
            let transfer = Transfer(request, onResponse: { [weak self] response in
                self?.begin(attempt, response) ?? false
            }, onData: { [weak self] chunk in
                self?.take(attempt, chunk) ?? false
            })
            let error = await transfer.run()
            //The bytes must be on the disk before the notes say the sum covers them
            try? attempt.handle?.synchronize()
            try? attempt.handle?.close()
            attempt.handle = nil
            let total = totalBytes

            if Task.isCancelled
            {
                if attempt.decision != nil, Self.size(of: partURL) != nil { saveInfo(attempt, total: total) }
                return .stopped
            }
            if let problem = attempt.problem
            {
                resetPartial()
                return .failed(problem)
            }
            switch attempt.decision
            {
            case .none:
                return .retry(DownloadPlanner.describe(error ?? URLError(.badServerResponse)), after: nil)
            case .failed(let reason):
                return .failed(reason)
            case .retryLater(let reason, let wait):
                return .retry(reason, after: wait)
            case .startAgain:
                resetPartial()
                return .again
            case .complete:
                break
            case .append, .restart:
                if Self.size(of: partURL) != nil { saveInfo(attempt, total: total) }
                if let writeError = attempt.writeError
                {
                    if (writeError as NSError).domain == NSPOSIXErrorDomain && (writeError as NSError).code == Int(ENOSPC)
                        || (writeError as? CocoaError)?.code == .fileWriteOutOfSpace
                    {
                        return .failed("The disk is full. Free some space, then resume: what was downloaded is kept.")
                    }
                    return .failed("The file could not be written: \(writeError.localizedDescription)")
                }
                if let error { return .retry(DownloadPlanner.describe(error), after: nil) }
                if total > 0, receivedBytes < total { return .retry("The connection dropped.", after: nil) }
            }
        }
        return verify(attempt)
    }

    private func begin(_ attempt: Attempt, _ response: HTTPURLResponse) -> Bool
    {
        let wait = DownloadPlanner.waitSeconds(retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                                               rateLimit: response.statusCode == 429 ? response.value(forHTTPHeaderField: "RateLimit") : nil)
        let decision = DownloadPlanner.interpret(status: response.statusCode, contentLength: response.expectedContentLength,
                                                 contentRange: response.value(forHTTPHeaderField: "Content-Range"),
                                                 existingBytes: attempt.existing, wait: wait)
        attempt.decision = decision
        var total: Int64 = 0
        switch decision
        {
        case .append(let size):
            total = size
        case .restart(let size):
            //The whole file is coming, so what is on disk is no use
            if attempt.existing > 0
            {
                setNote("The server could not resume, so this file is being downloaded again from the start.")
            }
            try? FileManager.default.removeItem(at: partURL)
            attempt.existing = 0
            if attempt.hash != nil { attempt.hash = RunningSHA256() }
            attempt.hashWasRestored = false
            total = max(size, 0)
        default:
            return false
        }
        if total <= 0 { total = expectedBytes ?? 0 }
        if let expectedBytes, total != expectedBytes
        {
            attempt.problem = "The file on the server is \(ByteText.string(total)), not the \(ByteText.string(expectedBytes)) its listing gave. Refresh the file list and try again."
            return false
        }

        if !FileManager.default.fileExists(atPath: partURL.path) { FileManager.default.createFile(atPath: partURL.path, contents: nil) }
        attempt.etag = response.value(forHTTPHeaderField: "ETag")
        do
        {
            let handle = try FileHandle(forWritingTo: partURL)
            try handle.seekToEnd()
            attempt.handle = handle
        }
        catch
        {
            attempt.writeError = error
            return false
        }
        lock.lock()
        lockedReceived = attempt.existing
        lockedTotal = total
        lock.unlock()
        saveInfo(attempt, total: total)
        attempt.windowStart = Date()
        onChange?()
        return true
    }

    private func take(_ attempt: Attempt, _ chunk: Data) -> Bool
    {
        guard let handle = attempt.handle else { return false }
        do
        {
            try handle.write(contentsOf: chunk)
        }
        catch
        {
            attempt.writeError = error
            //Some of it may have reached the disk, the next try reads it back
            return false
        }
        attempt.hash?.update(chunk)
        let count = Int64(chunk.count)
        attempt.sinceCheckpoint += count
        attempt.windowBytes += count
        let now = Date()
        lock.lock()
        lockedReceived += count
        let received = lockedReceived
        let total = lockedTotal
        if now.timeIntervalSince(attempt.windowStart) >= 1
        {
            lockedSpeed = Double(attempt.windowBytes) / now.timeIntervalSince(attempt.windowStart)
            attempt.windowStart = now
            attempt.windowBytes = 0
        }
        lock.unlock()

        if total > 0, received > total
        {
            attempt.problem = "The server sent more than the file's size, so the download cannot be trusted."
            return false
        }
        if attempt.sinceCheckpoint >= DownloadJob.CHECKPOINT_BYTES
        {
            //Bytes first, then the sum, so a tail damaged by a crash is caught on resume
            try? handle.synchronize()
            saveInfo(attempt, total: total)
        }
        if now.timeIntervalSince(attempt.lastReport) >= 0.2
        {
            attempt.lastReport = now
            onChange?()
        }
        return true
    }

    private func verify(_ attempt: Attempt) -> Outcome
    {
        let manager = FileManager.default
        let size = Self.size(of: partURL) ?? -1
        let wanted = expectedBytes ?? (totalBytes > 0 ? totalBytes : size)
        if size != wanted
        {
            resetPartial()
            return .failed("The downloaded file is the wrong size (\(ByteText.string(max(size, 0))) where \(ByteText.string(wanted)) was expected). Download it again.")
        }
        if let expectedSHA256
        {
            var sum = attempt.hash?.byteCount == size ? attempt.hash?.hex() : nil
            if sum != expectedSHA256
            {
                //The saved sum could be wrong, so read the whole file once more before throwing it away
                set(.checking)
                sum = (try? RunningSHA256.ofFile(partURL, shouldStop: { Task.isCancelled })) ?? nil
                if Task.isCancelled { return .stopped }
            }
            if sum != expectedSHA256
            {
                resetPartial()
                return .failed("The downloaded file is damaged: its SHA-256 sum does not match the one Hugging Face publishes. Download it again.")
            }
        }
        do
        {
            if manager.fileExists(atPath: destination.path) { try manager.removeItem(at: destination) }
            try manager.moveItem(at: partURL, to: destination)
        }
        catch
        {
            return .failed("The finished file could not be put in place: \(error.localizedDescription)")
        }
        try? manager.removeItem(at: infoURL)
        lock.lock()
        lockedReceived = size
        lockedTotal = size
        lock.unlock()
        return .finished
    }
}

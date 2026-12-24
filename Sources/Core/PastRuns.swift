import Foundation

//What happened when a model was opened on this Mac: the engine's own memory figures, the speed, and what failed
//The next plan for the same file starts from this. Kept in runs.json

struct PastRun: Codable, Equatable
{
    enum Failure: String, Codable
    {
        case memory
        case graphics //The card or its driver gave an error
        case slow //It opened, but the card was too full to be of use
    }

    var way: String
    var contextLength: Int
    var asked: UInt64 = 0 //The part of the plan that ran out
    var usedGraphics = false
    var step: Int = 512
    var flash = true
    var cacheBytes: UInt64 = 0 //Zero when the engine did not say
    var workingBytes: UInt64 = 0
    var speed: Double? //Tokens a second
    var replies = 0
    var failure: Failure?
    var version = AppInfo.version
    var date = Date()

    static let REMEMBERED: TimeInterval = 7 * 24 * 3600 //Another program may have had the memory that day
    static let LESS = [0.95, 0.8] //How much of it the next try may ask for, after one failure and after two. After three this way is given up
    static let CRAWL = 2.0 //Tokens a second
    static let WORTH_COUNTING = 32 //Shorter replies say little about the speed

    init(_ estimate: LoadEstimate, failure: Failure? = nil)
    {
        way = estimate.way
        contextLength = estimate.contextLength
        asked = estimate.asked
        usedGraphics = !estimate.strategy.nothingOnCard
        step = estimate.readingStep ?? Int(FitNumbers.BATCH_SLOTS)
        flash = estimate.flashAttention
        self.failure = failure
    }

    func stands(now: Date = Date()) -> Bool { version == AppInfo.version && now.timeIntervalSince(date) < PastRun.REMEMBERED }

    var stopsMemoryAsk: Bool { failure == .memory || failure == .slow }
}

struct PastRuns: Codable, Equatable
{
    var files: [String: [PastRun]] = [:]

    static let KEPT = 8 //For each model
    static var file: URL { AppInfo.dataFolder.appendingPathComponent("runs.json") }

    //Another size of file, Mac or engine starts from nothing
    static func key(id: String, bytes: UInt64, mac: String, ramBytes: UInt64, engine: String) -> String
    {
        "\(id) | \(bytes) | \(mac) | \(PlainWords.mac(ramBytes)) | \(engine)"
    }

    static func load(from file: URL = PastRuns.file) -> PastRuns
    {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(PastRuns.self, from: $0) } ?? PastRuns()
    }

    func save(to file: URL = PastRuns.file)
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    func runs(_ key: String, now: Date = Date()) -> [PastRun]
    {
        (files[key] ?? []).filter { $0.failure == nil || $0.stands(now: now) }
    }

    private mutating func put(_ run: PastRun, _ key: String)
    {
        files[key] = Array(([run] + (files[key] ?? [])).prefix(PastRuns.KEPT))
    }

    mutating func failed(_ estimate: LoadEstimate, _ failure: PastRun.Failure, key: String) { put(PastRun(estimate, failure: failure), key) }

    mutating func opened(_ estimate: LoadEstimate, report: EngineLogReport, key: String)
    {
        var run = PastRun(estimate)
        (run.cacheBytes, run.workingBytes) = (report.cacheBytes, report.workingBytes)
        //Only the same way at the same length is the same run, and its speed still counts
        if let index = files[key]?.firstIndex(where: { $0.failure == nil && $0.way == run.way })
        {
            let before = files[key]!.remove(at: index)
            if before.contextLength == run.contextLength { (run.speed, run.replies) = (before.speed, before.replies) }
        }
        put(run, key)
    }

    //Leans on the latest replies, as a Mac can be busy one day and free the next
    mutating func replied(_ estimate: LoadEstimate, tokens: Int, speed: Double, expected: Double?, unified: Bool, key: String)
    {
        guard tokens >= PastRun.WORTH_COUNTING, speed.isFinite, speed > 0,
              let index = files[key]?.firstIndex(where: { $0.failure == nil && $0.way == estimate.way }) else { return }
        var run = files[key]![index]
        run.speed = run.speed.map { $0 * 0.6 + speed * 0.4 } ?? speed
        run.replies += 1
        files[key]![index] = run
        //An overfull card gives no error, the speed only falls to almost nothing
        if !unified, estimate.strategy == .allOnCard, run.replies >= 2, let average = run.speed, let expected, average < PastRun.CRAWL, average < expected / 8
        {
            failed(estimate, .slow, key: key)
        }
    }

    //A setting changed by hand is a wish to try again
    mutating func forgetFailures(id: String)
    {
        for key in files.keys where key.hasPrefix(id + " | ") { files[key]?.removeAll { $0.failure != nil } }
    }
}

extension PastRun.Failure
{
    //Shown when a model was opened another way than first tried
    func notice(name: String, opened estimate: LoadEstimate) -> String
    {
        let length = estimate.contextLength.formatted(.number.locale(Locale(identifier: "en_GB")))
        switch self
        {
        case .memory, .slow: return "\(name) ran out of memory, so Localise opened it in a way that needs less. It can remember \(length) tokens of a chat."
        case .graphics: return "The graphics chip could not run \(name), so it runs on the processor. Replies are slower that way."
        }
    }
}

extension LoadEstimate
{
    var way: String { layoutID.isEmpty ? strategy.rawValue : layoutID }

    //Memory of the pool that this way fills
    var asked: UInt64 { unified || strategy.nothingOnCard ? ramBytes : gpuBytes }
}

extension EngineLogReport
{
    var cacheBytes: UInt64 { buffers.filter { $0.key.hasSuffix(" KV") || $0.key.hasSuffix(" RS") }.values.reduce(0, +) }
    var workingBytes: UInt64 { buffers.filter { $0.key.contains(" compute") }.values.reduce(0, +) }
}

extension GGUFInfo
{
    func ruledOut(_ estimate: LoadEstimate) -> Bool
    {
        if !estimate.strategy.nothingOnCard, past.contains(where: { $0.failure == .graphics }) { return true }
        let failed = past.filter { $0.stopsMemoryAsk && $0.way == estimate.way }.map { Double($0.asked) }
        guard let least = failed.min() else { return false }
        return failed.count > PastRun.LESS.count || Double(estimate.asked) > least * PastRun.LESS[failed.count - 1]
    }

    var lessonLearned: String?
    {
        switch past.first(where: { $0.failure != nil })?.failure
        {
        case .memory: return "A bigger plan ran out of memory on this Mac, so this one asks for less. Change any setting of this model to let Localise try again."
        case .graphics: return "The graphics chip could not run this model, so it runs on the processor."
        case .slow: return "The graphics card was too full last time and replies slowed to a crawl, so Localise now puts less on it."
        case nil: return nil
        }
    }

    func speed(_ estimate: LoadEstimate) -> Double? { past.first { $0.failure == nil && $0.way == estimate.way && $0.replies > 0 }?.speed }

    //How far the engine's real figures were from the sums, for the same settings
    func correction(step: Int, flash: Bool, cache: (Int) -> UInt64, working: (Int) -> UInt64) -> (cache: Double, working: Double)
    {
        guard let run = past.first(where: { $0.failure == nil && $0.cacheBytes > 0 && $0.step == step && $0.flash == flash }) else { return (1, 1) }
        func ratio(_ real: UInt64, _ sum: UInt64) -> Double
        {
            guard real > 0, sum > 0 else { return 1 }
            return min(max(Double(real) / Double(sum) * 1.05, 0.1), 8) //A little over, for the next length
        }
        return (ratio(run.cacheBytes, cache(run.contextLength)), ratio(run.workingBytes, working(run.contextLength)))
    }
}

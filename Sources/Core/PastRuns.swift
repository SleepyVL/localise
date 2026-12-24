import Foundation

//What happened when a model was opened on this Mac: the engine's own memory figures, the speed, and what failed
//It only decides where the next opening starts. It never says that a model does not run here. Kept in runs.json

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
    var unified = true
    var drafting = false
    var step: Int = 512
    var flash = true
    var cacheBytes: UInt64 = 0 //Zero when the engine did not say
    var workingBytes: UInt64 = 0
    var speed: Double? //Tokens a second
    var replies = 0
    var failure: Failure?
    var replying: Bool? //It opened, and failed while it was used
    var version = AppInfo.version
    var date = Date() //Of the press of Open, the same for all its tries

    static let REMEMBERED: TimeInterval = 24 * 3600
    static let LESS = [0.95, 0.8] //How much of it the next try may ask for, after one failure and after two. After three that way is left
    static let CRAWL = 2.0 //Tokens a second
    static let WORTH_COUNTING = 32 //Shorter replies say little about the speed

    init(_ estimate: LoadEstimate, failure: Failure? = nil, date: Date = Date())
    {
        way = estimate.way
        contextLength = estimate.contextLength
        asked = estimate.asked
        usedGraphics = !estimate.strategy.nothingOnCard || estimate.chipReadsFrom > 0
        step = estimate.readingStep ?? Int(FitNumbers.BATCH_SLOTS)
        flash = estimate.flashAttention
        unified = estimate.unified
        drafting = estimate.drafting
        self.failure = failure
        self.date = date
    }

    func stands(now: Date = Date()) -> Bool { version == AppInfo.version && now.timeIntervalSince(date) < PastRun.REMEMBERED }

    var stopsMemoryAsk: Bool { failure == .memory || failure == .slow }

    //Another program can fill the card or make it time out, and nothing here can tell. So once is not enough
    var needsTwo: Bool { failure == .graphics || !unified && usedGraphics }

    func sameRun(_ other: PastRun) -> Bool
    {
        way == other.way && contextLength == other.contextLength && drafting == other.drafting && step == other.step && flash == other.flash
    }

    //Having opened, this shows that the failed one was only a bad moment
    func disproves(_ failed: PastRun) -> Bool
    {
        if failed.failure == .graphics { return usedGraphics }
        return failed.asked <= asked && (usedGraphics == failed.usedGraphics || unified && usedGraphics)
    }
}

//What macOS could give a program without taking it from another
enum FreeMemory
{
    struct Reading: Equatable
    {
        var free: UInt64
        var wired: UInt64 //Held by the system and the graphics chip
    }

    static func bytes() -> UInt64? { read()?.free }

    //A model file that is only mapped counts as free already, except while the graphics chip holds it
    static func givenBack(plan: UInt64, footprint: UInt64, wired: UInt64) -> UInt64 { min(plan, footprint + wired) }

    static func read() -> Reading?
    {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats)
        {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = UInt64(stats.wire_count) + UInt64(stats.internal_page_count) + UInt64(stats.compressor_page_count)
        let taken = (pages - min(pages, UInt64(stats.purgeable_count))) * UInt64(getpagesize())
        let all = ProcessInfo.processInfo.physicalMemory
        return Reading(free: all > taken ? all - taken : 0, wired: UInt64(stats.wire_count) * UInt64(getpagesize()))
    }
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

    //The runs that worked, and the failures that count
    func runs(_ key: String, now: Date = Date()) -> [PastRun]
    {
        let all = files[key] ?? []
        let failed = all.filter { $0.failure != nil && $0.stands(now: now) }
        return all.filter { $0.failure == nil } + failed.filter
        { run in
            !run.needsTwo || Set(failed.filter { $0.needsTwo && ($0.failure == .graphics) == (run.failure == .graphics) }.map(\.date)).count > 1
        }
    }

    private mutating func put(_ run: PastRun, _ key: String)
    {
        let all = files[key] ?? []
        let alike = ([run] + all.filter { ($0.failure == nil) == (run.failure == nil) }).prefix(PastRuns.KEPT)
        files[key] = alike + all.filter { ($0.failure == nil) != (run.failure == nil) }
    }

    //One press of Open counts once for each way, by the smallest that failed
    mutating func failed(_ run: PastRun, key: String)
    {
        func same(_ other: PastRun) -> Bool { other.failure == run.failure && other.way == run.way && other.date == run.date }
        if let before = files[key]?.first(where: same), before.asked <= run.asked { return }
        files[key]?.removeAll(where: same)
        put(run, key)
    }

    mutating func opened(_ estimate: LoadEstimate, report: EngineLogReport, key: String)
    {
        var run = PastRun(estimate)
        (run.cacheBytes, run.workingBytes) = (report.cacheBytes, report.workingBytes)
        //The plan adds the copied weight itself, and counts the processor's buffer apart
        if estimate.chipReadsFrom > 0 { run.workingBytes = report.workingBytes - report.cardWorkingBytes }
        if estimate.strategy == .mostlyOnChip { run.workingBytes = report.cardWorkingBytes - min(report.cardWorkingBytes, estimate.copiedBytes) }
        files[key]?.removeAll { $0.failure != nil && $0.failure != .slow && $0.replying != true && run.disproves($0) }
        if let index = files[key]?.firstIndex(where: { $0.failure == nil && $0.sameRun(run) })
        {
            let before = files[key]!.remove(at: index)
            (run.speed, run.replies) = (before.speed, before.replies)
        }
        put(run, key)
    }

    //Leans on the latest replies, as a Mac can be busy one day and free the next
    mutating func replied(_ estimate: LoadEstimate, _ message: ChatMessage, expected: Double?, opening: Date = Date(), key: String)
    {
        //A reply that broke off has figures too, but it is no success
        guard message.error == nil, let stats = message.stats else { return }
        let (made, tokens, speed) = (PastRun(estimate), stats.predictedTokens, stats.tokensPerSecond)
        let readByChip = estimate.chipReadsFrom == 0 || stats.promptTokens >= estimate.chipReadsFrom //From the SSD the chip only reads the longer messages
        if tokens > 0 { files[key]?.removeAll { $0.replying == true && made.disproves($0) && (readByChip || $0.failure != .graphics) } }
        guard tokens >= PastRun.WORTH_COUNTING, speed.isFinite, speed > 0,
              let index = files[key]?.firstIndex(where: { $0.failure == nil && $0.sameRun(made) }) else { return }
        var run = files[key]![index]
        run.speed = run.speed.map { $0 * 0.6 + speed * 0.4 } ?? speed
        run.replies += 1
        files[key]![index] = run
        if (run.speed ?? 0) >= PastRun.CRAWL { files[key]?.removeAll { $0.failure == .slow && $0.asked <= made.asked } }
        //An overfull card gives no error, the speed only falls to almost nothing
        if !estimate.unified, estimate.strategy == .allOnCard, run.replies >= 2, let average = run.speed, let expected, average < PastRun.CRAWL, average < expected / 8
        {
            failed(PastRun(estimate, failure: .slow, date: opening), key: key)
        }
    }

    //Open anyway, or a setting changed by hand, is a wish to try again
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
        case .graphics: return "The graphics chip gave an error with \(name), so it runs on the processor this time. Replies are slower that way."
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
    var cardWorkingBytes: UInt64 { buffers.filter { $0.key.contains(" compute") && !EngineLogReport.onProcessor($0.key) }.values.reduce(0, +) }
}

extension GGUFInfo
{
    func ruledOut(_ estimate: LoadEstimate) -> Bool
    {
        let failed = past + tried
        if !estimate.strategy.nothingOnCard, failed.contains(where: { $0.failure == .graphics }) { return true }
        //On Apple silicon the ways that use the graphics chip fill the same memory
        func alike(_ run: PastRun) -> Bool { run.stopsMemoryAsk && (run.way == estimate.way || estimate.unified && run.usedGraphics && run.way != LoadStrategy.fromDisk.rawValue && !estimate.strategy.nothingOnCard) }
        guard let least = failed.filter(alike).map({ Double($0.asked) }).min() else { return false }
        //Only this press of Open gives a way up. What is remembered just asks for less
        let tries = tried.filter(alike).count
        return tries > PastRun.LESS.count || Double(estimate.asked) > least * PastRun.LESS[max(tries, 1) - 1]
    }

    //The part of the experts kept in memory can be any size, so it shrinks to what is left after a failure
    var memoryCeiling: UInt64?
    {
        let failed = (past + tried).filter { $0.failure == .memory && $0.unified }
        guard let least = failed.map({ Double($0.asked) }).min() else { return nil }
        let tries = tried.filter { $0.failure == .memory && $0.way == LoadStrategy.fromDisk.rawValue }.count
        return UInt64(least * PastRun.LESS[min(max(tries, 1), PastRun.LESS.count) - 1])
    }

    func hasFailed(_ failure: PastRun.Failure) -> Bool { (past + tried).contains { $0.failure == failure } }

    var lessonLearned: String?
    {
        let again = "Change how it is loaded, such as its context length, to let Localise try again."
        if hasFailed(.graphics) { return "The graphics chip gave errors with this model, so it starts on the processor for now. " + again }
        if hasFailed(.slow) { return "The graphics card was too full last time and replies slowed to a crawl, so Localise now puts less on it. " + again }
        return hasFailed(.memory) ? "A bigger plan ran out of memory last time, so this one asks for less. " + again : nil
    }

    func speed(_ estimate: LoadEstimate) -> Double?
    {
        let made = PastRun(estimate)
        return past.first { $0.failure == nil && $0.sameRun(made) && $0.replies > 0 }?.speed
    }

    //How far the engine's real figures were from the sums, only for the very same settings
    func correction(context: Int, step: Int, flash: Bool, drafting: Bool, cache: UInt64, working: UInt64) -> (cache: Double, working: Double)
    {
        guard let run = past.first(where: { $0.failure == nil && $0.cacheBytes > 0 && $0.contextLength == context && $0.step == step && $0.flash == flash && $0.drafting == drafting })
        else { return (1, 1) }
        func ratio(_ real: UInt64, _ sum: UInt64) -> Double
        {
            guard real > 0, sum > 0 else { return 1 }
            //A little over, but a plan that was enough must not grow by having worked
            let share = Double(real) / Double(sum)
            return min(max(share <= 1 ? min(share * 1.05, 1) : share * 1.05, 0.1), 8)
        }
        return (ratio(run.cacheBytes, cache), ratio(run.workingBytes, working))
    }
}

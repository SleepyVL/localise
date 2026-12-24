import Foundation

//Says how a model will run on this Mac, and why

enum RunVerdict: Equatable
{
    case well
    case slowly
    case fits //There is no engine yet, so nothing is known about speed
    case tooBig
    case tooBigAsSet

    var words: String
    {
        switch self
        {
        case .well: return "Runs well here"
        case .slowly: return "Runs slowly here"
        case .fits: return "Fits this Mac"
        case .tooBig: return "Too big for this Mac"
        case .tooBigAsSet: return "Too big as it is set"
        }
    }
}

//Bytes a second. Models get about 70% of what the maker states
struct MemorySpeed: Equatable
{
    static let USABLE = 0.7
    static let INTEL = 40e9
    static let CARD = 190e9

    //Apple's stated speeds, with the lower one where a chip has two
    static let CHIPS: [String: Double] = [
        "Apple M1": 68e9, "Apple M1 Pro": 200e9, "Apple M1 Max": 400e9, "Apple M1 Ultra": 800e9,
        "Apple M2": 100e9, "Apple M2 Pro": 200e9, "Apple M2 Max": 400e9, "Apple M2 Ultra": 800e9,
        "Apple M3": 100e9, "Apple M3 Pro": 150e9, "Apple M3 Max": 300e9, "Apple M3 Ultra": 819e9,
        "Apple M4": 120e9, "Apple M4 Pro": 273e9, "Apple M4 Max": 410e9,
        "Apple M5": 153e9, "Apple M5 Pro": 307e9, "Apple M5 Max": 460e9]
    static let MEASURED_ON = "MacBookPro16,1"

    var memory: Double
    var card = CARD * USABLE
    var isMeasured: Bool

    init(chip: String, model: String = "")
    {
        memory = (chip.contains("Intel") ? Self.INTEL : Self.CHIPS[chip] ?? Self.least(of: chip)) * Self.USABLE
        isMeasured = model == Self.MEASURED_ON
    }

    private static func least(of chip: String) -> Double
    {
        let words = chip.split(separator: " ")
        guard words.count > 2, words[1].hasPrefix("M") else { return 68e9 }
        return ["Pro": 150e9, "Max": 300e9, "Ultra": 800e9][String(words[2])] ?? 68e9
    }

    static let model = asked("hw.model")
    static let here = MemorySpeed(chip: asked("machdep.cpu.brand_string"), model: model)

    func placed(_ measured: String) -> String { isMeasured ? measured : measured.replacingOccurrences(of: "on this Mac", with: "on a similar Mac") }

    private static func asked(_ name: String) -> String
    {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var text = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &text, &size, nil, 0) == 0 else { return "" }
        return String(cString: text)
    }
}

struct RunOutlook: Equatable
{
    //Tokens a second, a little above reading speed
    static let WELL = 8.0
    //Seconds to hand one layer from the card to the processor and back
    static let HANDOVER = 0.003
    //Bytes a second from the SSD, on the low side
    static let SSD = 1.5e9
    //Part of the experts missing from memory that a token still asks for. The most used ones are the ones kept
    static let MISSED = 0.2
    //The same for kinds of model it was never measured with. If none were used more than others it would be 1
    static let MISSED_UNTRIED = 0.4

    var verdict: RunVerdict
    var reason: String

    init(_ estimate: LoadEstimate, info: GGUFInfo, budget: MemoryBudget, speed: MemorySpeed?)
    {
        if estimate.verdict == .tooBig
        {
            verdict = .tooBig
            reason = estimate.notes.first ?? "Needs more memory than this Mac can give it."
            if info.layout != nil, !estimate.advice.isEmpty { reason += " " + estimate.advice }
            return
        }
        guard let speed else
        {
            verdict = .fits
            reason = "It fits in this Mac's memory. How fast it runs cannot be said before there is an engine."
            return
        }
        let place = Self.place(estimate)
        if let own = info.speed(estimate)
        {
            verdict = own >= Self.WELL ? .well : .slowly
            reason = "\(place) In your last chats it wrote about \(own < 10 ? String(format: "%.1f", own) : String(Int(own.rounded()))) tokens a second."
            return
        }
        if let measured = Self.measured(estimate, info: info, budget: budget), let rate = Self.rate(in: measured)
        {
            verdict = rate >= Self.WELL ? .well : .slowly
            reason = "\(place) Measured: \(speed.placed(measured))."
            return
        }
        verdict = Self.tokensPerSecond(estimate, info: info, speed: speed) >= Self.WELL ? .well : .slowly
        reason = place + (verdict == .well ? " By an estimate, it writes faster than most people read." : " By an estimate, it writes slower than most people read.")
    }

    //Every token reads all the weights once, so the time is their size over the memory speed
    static func tokensPerSecond(_ estimate: LoadEstimate, info: GGUFInfo, speed: MemorySpeed) -> Double
    {
        let (shared, experts) = (Double(info.sharedRead), Double(info.expertsRead))
        let seconds: Double
        switch estimate.strategy
        {
        case .allOnCard: seconds = (shared + experts) / (estimate.unified ? speed.memory : speed.card)
        case .expertsInMemory where !estimate.unified:
            let waiting = Double(min(estimate.cpuExpertLayers, estimate.expertLayers))
            let part = experts * waiting / Double(max(estimate.expertLayers, 1))
            seconds = (shared + experts - part) / speed.card + part / speed.memory + waiting * HANDOVER
        case .tiered: seconds = shared / speed.card + experts / speed.memory
        case .fromDisk:
            let held = Double(estimate.keptBytes) / Double(max(FitCalculator.layout(of: info).totalExpertBytes, 1))
            seconds = (shared + experts) / speed.memory + experts * (1 - min(held, 1)) * (FitNumbers.DISK_TRIED.contains(info.architecture) ? MISSED : MISSED_UNTRIED) / SSD
        case .mostlyOnChip:
            let count = Double(estimate.cpuExpertLayers > 0 ? estimate.cpuExpertLayers : estimate.totalLayers - estimate.gpuLayers)
            let part = estimate.cpuExpertLayers > 0 ? experts * count / Double(max(estimate.expertLayers, 1)) : shared * count / Double(max(estimate.totalLayers, 1))
            seconds = (shared + experts + part) / speed.memory + count * HANDOVER / 6 //In one memory nothing has to be copied
        //Splitting by layers is only a little faster than the processor alone
        case .splitLayers, .processorOnly, .processorPreferred, .expertsInMemory: seconds = (shared + experts) / speed.memory
        }
        return seconds > 0 ? 1 / seconds : .infinity
    }

    private static func measured(_ estimate: LoadEstimate, info: GGUFInfo, budget: MemoryBudget) -> String?
    {
        if let layering = estimate.layering { return layering.untested || layering.measured.isEmpty ? nil : layering.measured }
        let same: LayeringStrategy
        switch estimate.strategy
        {
        case .processorOnly, .processorPreferred: same = .processor
        case .expertsInMemory where estimate.cpuExpertLayers >= estimate.expertLayers: same = .expertsInMemory
        default: return nil
        }
        return budget.tuning[info.architecture]?.layouts.first { $0.strategy == same && !$0.measured.isEmpty }?.measured
    }

    static func rate(in measured: String) -> Double?
    {
        guard let end = measured.range(of: " tokens a second") else { return nil }
        let figures = measured[..<end.lowerBound].components(separatedBy: " to ").map { Double($0) }
        guard (1...2).contains(figures.count), !figures.contains(nil) else { return nil }
        return figures.compactMap { $0 }.reduce(0, +) / Double(figures.count)
    }

    private static func place(_ estimate: LoadEstimate) -> String
    {
        switch estimate.strategy
        {
        case .allOnCard: return estimate.unified ? "All of it fits in the memory the graphics chip can use." : "All of it fits on the graphics card."
        case .expertsInMemory: return "The graphics card and the processor share it, with its experts in normal memory."
        case .splitLayers: return "\(estimate.gpuLayers) of its \(estimate.totalLayers) layers are on the graphics card and the processor does the rest."
        case .processorOnly, .processorPreferred: return "It runs on the processor."
        case .fromDisk: return "It is bigger than the memory this Mac can give it, so parts of it are read from the SSD as it goes."
        case .mostlyOnChip: return "The graphics chip does most of the work and the processor the rest."
        case .tiered: return "The graphics card runs it, with its most used experts there and the others on the processor."
        }
    }
}

extension GGUFInfo
{
    var expertsRead: UInt64
    {
        let experts = FitCalculator.layout(of: self).totalExpertBytes
        guard isMixtureOfExperts, expertUsedCount > 0, expertUsedCount < expertCount else { return experts }
        return experts / UInt64(expertCount) * UInt64(expertUsedCount)
    }

    //The word tables are looked up a line at a time, so they do not count
    var sharedRead: UInt64
    {
        let layout = FitCalculator.layout(of: self)
        return layout.blockBytes.reduce(0, +) + layout.outputBytes - layout.totalExpertBytes
    }
}

import Foundation

//A model that spills out of the graphics card gets very slow, so pick a context that fits

enum FitNumbers
{
    static let MEGABYTE: UInt64 = 1024 * 1024

    //For the screen and the driver, llama.cpp keeps the same 1024 MiB
    static let CARD_RESERVE_BYTES: UInt64 = 1024 * MEGABYTE
    static let UNIFIED_SHARE_PERCENT: UInt64 = 70
    //The rest is left for macOS and other apps
    static let RAM_SHARE_PERCENT: UInt64 = 75
    static let HOST_OVERHEAD_BYTES: UInt64 = 512 * MEGABYTE

    //The working buffer grows with context x batch, and is much bigger without flash attention
    static let WORKING_BASE_BYTES: UInt64 = 256 * MEGABYTE
    static let BATCH_SLOTS: UInt64 = 512 //llama.cpp's default --ubatch-size
    static let CELL_BYTES_FLASH: UInt64 = 10
    static let CELL_BYTES_PER_HEAD: UInt64 = 4
    static let CELL_BYTES_EXTRA: UInt64 = 4

    //Radeon Pro 5500M through Vulkan: kq = context x heads x 2048
    //working = kq x (heads + 1) / heads + 40 MiB, plus kq again from 1 GiB
    static let VULKAN_KQ_BYTES_PER_HEAD_TOKEN: UInt64 = 2048
    static let VULKAN_BASE_BYTES: UInt64 = 40 * MEGABYTE
    static let VULKAN_DOUBLING_BYTES: UInt64 = 1024 * MEGABYTE

    //No faster on the Intel Mac, so the room is left free
    static let EXPERTS_FILL_CARD = false
    //Splitting writes faster, except for expert models which are never split
    static let SPLIT_DENSE_MODELS = true

    static let CACHE_BYTES_PER_NUMBER: UInt64 = 2
    static let FALLBACK_EXPERT_SHARE = 0.9

    static let PROCESSOR_PREFERRED_TEXT = "Runs on the processor: faster than sharing whole layers with the graphics card for this model on this Mac"
    static let TIER_MARGIN_BYTES: UInt64 = 256 * 1024 * 1024
    static let TIER_MINIMUM_BYTES: UInt64 = 256 * 1024 * 1024
    //A smaller step reads slower but leaves more room for experts
    static let READING_STEPS: [(tokens: Int, leaves: UInt64)] = [(512, 2560), (256, 1536), (128, 1024), (64, 512), (32, 256)]
        .map { ($0.0, UInt64($0.1) * 1024 * 1024) }
    static let TIER_SMALL_BYTES: UInt64 = 2048 * 1024 * 1024 //Fewer experts than this is noticeably slower
    static let LONG_CONTEXT = 32768
    static let LONG_CONTEXT_TEXT = "A context this long takes graphics memory that the experts would use, so replies are slower than at 16,384. Reading a very long chat for the first time can take many minutes."
    static let LAYERING_RULE = "A layer count or expert placement set by hand takes over from the layering. Choosing a layering puts both back on Auto."
    //Reading experts from the SSD, measured on a MacBook Air M4 with 16 GB
    static let DISK_SHARE_PERCENT: UInt64 = 70 //Above this macOS starts taking the experts back
    static let DISK_KEPT_PERCENT: UInt64 = 40 //Keeping half of the memory was slower than this
    static let DISK_LEAST_BYTES: UInt64 = 2048 * MEGABYTE
    static let DISK_LEAVES_BYTES: UInt64 = 12 * 1024 * MEGABYTE //On a bigger Mac the share above would leave far more than macOS needs. Not measured
    static let DISK_LEAST_PART: UInt64 = 8 //Keeping less than an eighth was never tried
    static let DISK_READING_STEP = 2048
    static let DISK_TRIED: Set<String> = ["qwen4exp"]
    static let CHIP_READS_FROM = 64 //In the SSD mode the graphics chip reads prompts in batches of this many tokens or more. 0 is off, 32 the least
    static let CHIP_READING_BYTES: UInt64 = 300 * MemoryBudget.MEGABYTE //About 250 measured with Qwen4 at the length below
    static let CHIP_READING_CONTEXT = 16_384
    static let SPARE_LEAST_BYTES: UInt64 = 256 * MEGABYTE
    static let SPARE_MOST_BYTES: UInt64 = 2 << 30
    static let POINTS_LEAST = 4 //A turn makes up to three. With these a reply can be made again and the last message changed without reading the chat again
    static let POINTS_MOST = 32 //The engine's own number
    //On Apple silicon a model a little over the graphics chip's limit runs there with a few layers left to the processor. Not a model with experts: leaving a 24 GB Mac 4.5 GB, one wrote slower than from the SSD and pushed everything else out
    static let SHARE_ON_APPLE = true
    static let SHARED_LEAVES_BYTES: UInt64 = 8192 * MEGABYTE //For macOS and other apps
    static let WIDE = 4096.0 //Working memory was measured on models up to this width
    static let CONTEXT_WORTH_HAVING = 4096 //Shorter than this, a model that thinks has no room left to answer
    static let SPLIT_EXPERTS_TEXT = "Runs on the processor. An expert model that shares its work with a graphics card like this one tends to stall, so Localise does not split it"
    static let FAR_TOO_BIG_PERCENT: UInt64 = 85 //Above this much of all memory the graphics chip is not even asked
    static let CARD_OVERRIDE_WARNING = "On this Mac this model stalls for seconds at a time when it shares the work with the graphics card. Left on Auto it runs on the processor alone, which measured faster."
}

//Filled in from engine.json, so change the figures there
struct ArchitectureTuning: Equatable
{
    var preferProcessor = false
    var cacheBytesPerToken: UInt64?
    var cacheFixedBytes: UInt64 = 0
    var workingBytesByContext: [Int: UInt64] = [:]
    var workingBytesByStep: [Int: [Int: UInt64]] = [:]
    var maxContextExpertsInMemory: Int?
    var draftCardBytes: UInt64 = 0
    var layouts: [LayoutTuning] = []
    var withheld: [WithheldLayout] = []
    var listsLayouts = false
    var defaultLayout = ""
    var source = ""

    func reading(step: Int) -> ArchitectureTuning?
    {
        if step == Int(FitNumbers.BATCH_SLOTS) { return self }
        guard let measured = workingBytesByStep[step], !measured.isEmpty else { return nil }
        var result = self
        result.workingBytesByContext = measured
        return result
    }

    //Straight lines between the measured sizes, nil when nothing was measured
    func workingBytes(contextLength: Int) -> UInt64?
    {
        let points = workingBytesByContext.sorted { $0.key < $1.key }.filter { $0.key > 0 }
        guard let first = points.first, let last = points.last else { return nil }
        let context = Double(max(contextLength, 0))
        if points.count == 1 { return UInt64(Double(first.value) * context / Double(first.key)) }
        var low = first
        var high = last
        for index in 1..<points.count
        {
            low = points[index - 1]
            high = points[index]
            if context <= Double(high.key) { break }
        }
        let slope = (Double(high.value) - Double(low.value)) / Double(high.key - low.key)
        return UInt64(max(0, Double(low.value) + slope * (context - Double(low.key))))
    }
}

enum LayeringStrategy: String, Equatable
{
    case processor
    case expertsInMemory
    case tiered

    init?(named name: String?)
    {
        switch name?.lowercased()
        {
        case "processor": self = .processor
        case "expertsinmemory": self = .expertsInMemory
        case "tiered": self = .tiered
        default: return nil
        }
    }
}

struct LayoutTuning: Equatable, Identifiable
{
    static let TIER_PLACEHOLDER = "${TIER_MB}"

    var id: String
    var name: String
    var summary = ""
    var strategy: LayeringStrategy
    var args: [String]
    var environment: [String: String] = [:]
    var folderValues: [String] = []
    var tierBytes: UInt64?
    var tierLimitBytes: UInt64?
    var choosesReadingStep = false
    var requiresMetadata = "" //A header key that must be at least 1
    var measured = ""
    var experimental = false
    var companion: EngineCompanion? //Another engine that runs this layering

    var support: ExpertSupport?
    var untested = false

    var title: String { untested ? name + " (untested)" : (experimental ? name + " (experimental)" : name) }

    var estimatesMemory: Bool { support != nil }

    var explanation: String
    {
        var text = summary
        if !text.isEmpty, !".!?".contains(text.last ?? ".") { text += "." }
        if !measured.isEmpty { text += (text.isEmpty ? "" : " ") + "Measured: \(measured)." }
        if let companion { text += (text.isEmpty ? "" : " ") + "Runs on its own engine, \(companion.engine.id)." }
        if untested { text = "Untested with this kind of model: it may fail or give wrong answers. Automatic is the way back. " + text }
        else if experimental { text = "Experimental. " + text }
        if estimatesMemory { text += (text.isEmpty ? "" : " ") + "Its graphics memory is an estimate on the high side, not a measurement." }
        return text
    }

    func arguments(tierBytes: UInt64) -> [String]
    {
        args.map { $0.replacingOccurrences(of: LayoutTuning.TIER_PLACEHOLDER, with: String(tierBytes / MemoryBudget.MEGABYTE)) }
    }
}

enum WorkingRule: String, Equatable
{
    case standard
    case measuredVulkan
}

struct MemoryBudget: Equatable
{
    var ramBytes: UInt64
    var gpuBytes: UInt64
    var unified: Bool //True on Apple silicon, where both share one pool
    var cardBytes: UInt64 = 0
    var cardName = ""
    var workingRule = WorkingRule.standard
    var tuning: [String: ArchitectureTuning] = [:]
    var pictures = PictureTuning()
    var setAsideBytes: UInt64 = 0 //Used by the picture reader, and counted in every sum
    var expertTuning: ArchitectureTuning? //Use tuning(for:), which knows when these apply
    var readsExperts = false //True when the engine can read experts from the SSD as they are needed
    var chipReadsFrom = 0 //Then the graphics chip can read the prompts, 0 for not

    static let MEGABYTE: UInt64 = 1024 * 1024
    static let GIGABYTE: UInt64 = 1024 * 1024 * 1024

    static func discrete(vramMB: Int, ramBytes: UInt64, reserveMB: Int? = nil, name: String = "") -> MemoryBudget
    {
        let total = UInt64(max(0, vramMB)) * MEGABYTE
        let reserve = reserveMB.map { UInt64(max(0, $0)) * MEGABYTE } ?? FitNumbers.CARD_RESERVE_BYTES
        return MemoryBudget(ramBytes: ramBytes, gpuBytes: total > reserve ? total - reserve : 0, unified: false, cardBytes: total, cardName: name)
    }

    static func unifiedMemory(ramBytes: UInt64, workingSetBytes: UInt64? = nil, name: String = "") -> MemoryBudget
    {
        let share = ramBytes / 100 * FitNumbers.UNIFIED_SHARE_PERCENT
        let usable = workingSetBytes.map { min($0, ramBytes / 100 * FitNumbers.RAM_SHARE_PERCENT) } ?? share
        return MemoryBudget(ramBytes: ramBytes, gpuBytes: usable, unified: true, cardBytes: ramBytes, cardName: name)
    }

    static func processorOnly(ramBytes: UInt64) -> MemoryBudget
    {
        MemoryBudget(ramBytes: ramBytes, gpuBytes: 0, unified: false)
    }

    var ramLimitBytes: UInt64 { ramBytes / 100 * FitNumbers.RAM_SHARE_PERCENT }
    var processorOnly: Bool { !unified && gpuBytes == 0 }
    var sharedLimitBytes: UInt64 { ramBytes > FitNumbers.SHARED_LEAVES_BYTES ? ramBytes - FitNumbers.SHARED_LEAVES_BYTES : 0 }
}

enum FitVerdict: String, Codable, Equatable
{
    case fitsOnGPU
    case partlyOnCPU
    case tooBig

    var label: String
    {
        switch self
        {
        case .fitsOnGPU: return "Fits on the graphics card"
        case .partlyOnCPU: return "Runs partly on the processor"
        case .tooBig: return "Too big for this Mac"
        }
    }
}

enum LoadStrategy: String, Codable, Equatable
{
    case allOnCard
    case expertsInMemory
    case splitLayers
    case processorOnly
    case processorPreferred
    case tiered
    case fromDisk
    case mostlyOnChip

    var nothingOnCard: Bool { self == .processorOnly || self == .processorPreferred || self == .fromDisk }
}

//nil leaves the choice to the planner
struct LoadChoices: Equatable
{
    var contextLength: Int?
    var gpuLayers: Int?
    var cpuExpertLayers: Int? //Counted from the first layer
    var flashAttention = true
    var drafting = false
    var flashChoice: Bool?
    var draftingWanted = true
    var layering: String?
    var pictures: PictureReader?

    static let automatic = LoadChoices()
}

struct LoadEstimate: Equatable
{
    var contextLength: Int
    var gpuLayers: Int
    var totalLayers: Int
    var weightsBytes: UInt64
    var contextBytes: UInt64
    var overheadBytes: UInt64
    var gpuBytes: UInt64
    var ramBytes: UInt64
    var verdict: FitVerdict
    var notes: [String] = []
    var strategy: LoadStrategy = .allOnCard
    var cpuExpertLayers = 0
    var expertLayers = 0
    var flashAttention = true
    var gpuWeightsBytes: UInt64 = 0
    var gpuContextBytes: UInt64 = 0
    var gpuWorkingBytes: UInt64 = 0
    var copiedBytes: UInt64 = 0 //The part of it that holds a weight of the processor's while the chip uses it
    var ramWeightsBytes: UInt64 = 0
    var unified = false
    var figureSource = ""
    var layoutID = ""
    var layoutName = ""
    var layering: LayoutTuning?
    var readingStep: Int?
    var tierBytes: UInt64 = 0 //Part of gpuBytes
    var keptBytes: UInt64 = 0 //Experts held in memory when the rest are read from the SSD
    var chipReadsFrom = 0
    var chipReadingBytes: UInt64 = 0
    var pictures: PicturePlan?
    var picturesLeftOut: String?
    var advice = "" //What would work instead, when this does not
    var spareBytes: UInt64 = 0 //Left for the chats that are not open
    var savedPoints: Int? //Of the open chat, for models that cannot step back in it by themselves
    var avoidsGraphics = false
    var drafting = false

    var totalBytes: UInt64 { weightsBytes + contextBytes + overheadBytes + (pictures?.totalBytes ?? 0) }
    var fullyOnGPU: Bool { gpuLayers >= totalLayers }
    var isMixtureOfExperts: Bool { expertLayers > 0 }

    //What it takes of the memory that every program shares, and the most it may
    func pool(_ budget: MemoryBudget) -> (bytes: UInt64, limit: UInt64)
    {
        (ramBytes, strategy == .mostlyOnChip ? budget.sharedLimitBytes : budget.unified ? budget.gpuBytes : budget.ramLimitBytes)
    }

    //What the graphics chip uses cannot be dropped, so a model that fits can still push everything else out
    func crowdedNote(free: UInt64?, budget: MemoryBudget) -> String?
    {
        //The SSD mode fills its limit on purpose and gives memory back
        guard verdict != .tooBig, strategy != .fromDisk, let free, free < pool(budget).bytes else { return nil }
        return "Less memory is free than this model needs. Closing other apps first may help."
    }

    //So much is missing that the app asks before opening it
    func shortage(free: UInt64?) -> MemoryShortage?
    {
        guard verdict != .tooBig, strategy != .fromDisk, let free, ramBytes > free + MemoryShortage.MARGIN else { return nil }
        return MemoryShortage(needed: ramBytes, free: free)
    }

    var headline: String
    {
        if verdict == .tooBig { return FitVerdict.tooBig.label }
        return layoutName.isEmpty ? where_ : "Layering: \(layoutName). \(where_)"
    }

    private var where_: String
    {
        switch strategy
        {
        case .allOnCard: return unified ? "Fits in this Mac's memory" : "All on the graphics card"
        case .expertsInMemory: return "Experts in memory, the rest on the graphics card"
        case .splitLayers: return "\(gpuLayers) of \(totalLayers) layers on the graphics card"
        case .processorOnly: return "Runs on the processor"
        case .processorPreferred: return figureSource.isEmpty ? FitNumbers.SPLIT_EXPERTS_TEXT : FitNumbers.PROCESSOR_PREFERRED_TEXT
        case .tiered: return "Every layer on the graphics card, with the most used experts beside them"
        case .fromDisk: return "Reads parts of the model from the SSD as it goes"
        case .mostlyOnChip: return "Mostly on the graphics chip, the rest on the processor"
        }
    }

    var placement: String
    {
        switch strategy
        {
        case .allOnCard: return "all \(totalLayers) layers on the graphics card"
        case .expertsInMemory:
            return cpuExpertLayers >= expertLayers ? "\(totalLayers) layers on the graphics card, experts in memory"
                                                   : "\(totalLayers) layers on the graphics card, experts of \(cpuExpertLayers) in memory"
        case .splitLayers: return "\(gpuLayers) of \(totalLayers) layers on the graphics card"
        case .processorOnly: return "processor only"
        case .processorPreferred: return layoutName.isEmpty && !figureSource.isEmpty ? "processor only, the faster layout for this model here" : "processor only"
        case .tiered: return "\(totalLayers) layers and \(ByteText.string(tierBytes)) of experts on the graphics card"
        case .fromDisk: return "processor only, with \(ByteText.string(keptBytes)) of experts in memory and the others read from the SSD"
        case .mostlyOnChip: return "\(gpuLayers) of \(totalLayers) layers on the graphics chip"
        }
    }
}

struct MemoryShortage: Equatable
{
    //macOS finds this much by itself, by squeezing what other apps are not using
    static let MARGIN: UInt64 = 1536 * MemoryBudget.MEGABYTE
    static let TITLE = "Not enough memory is free right now"
    static let ADVICE = "Closing other apps first helps. If you open it anyway, the whole Mac could slow down while it is open."

    var needed: UInt64
    var free: UInt64
    var closing: String? //The model in use now, which makes room for this one

    func words(name: String) -> String
    {
        let room = closing.map { "will be free once \($0 == name ? "the copy open now" : $0) is closed" } ?? "is free right now"
        return "\(name) needs about \(ByteText.string(needed)) of this Mac's memory, and about \(ByteText.string(free)) \(room)."
    }
}

enum FitCalculator
{
    static let OVERHEAD_BYTES = FitNumbers.HOST_OVERHEAD_BYTES
    static let MINIMUM_CONTEXT = 2048
    static let COMFORTABLE_CONTEXT = 4096
    static let DEFAULT_PREFERRED_CONTEXT = 8192

    //A key and a value for each token, in 16-bit floats
    static func cacheBytesPerLayerToken(_ info: GGUFInfo) -> UInt64
    {
        var keyLength = info.keyLength
        var valueLength = info.valueLength
        if keyLength == 0, info.headCount > 0 { keyLength = info.embeddingLength / info.headCount }
        if valueLength == 0 { valueLength = keyLength }
        let heads = info.headCountKV > 0 ? info.headCountKV : info.headCount
        if keyLength == 0 || heads == 0
        {
            return max(16 * 1024, info.weightBytes / 65536) / UInt64(max(info.blockCount, 1))
        }
        return UInt64(heads) * UInt64(keyLength + valueLength) * FitNumbers.CACHE_BYTES_PER_NUMBER
    }

    static func contextBytesPerToken(_ info: GGUFInfo) -> UInt64
    {
        cacheBytesPerLayerToken(info) * UInt64(max(info.blockCount, 1))
    }

    static func workingBytes(_ info: GGUFInfo, contextLength: Int, flashAttention: Bool, rule: WorkingRule = .standard) -> UInt64
    {
        let heads = UInt64(max(info.headCount, 1))
        let context = UInt64(max(contextLength, 0))
        if rule == .measuredVulkan, !flashAttention
        {
            let kq = context * heads * FitNumbers.VULKAN_KQ_BYTES_PER_HEAD_TOKEN
            return kq / heads * (heads + 1) + FitNumbers.VULKAN_BASE_BYTES + (kq >= FitNumbers.VULKAN_DOUBLING_BYTES ? kq : 0)
        }
        let cell = flashAttention ? FitNumbers.CELL_BYTES_FLASH
                                  : FitNumbers.CELL_BYTES_PER_HEAD * heads + FitNumbers.CELL_BYTES_EXTRA
        return UInt64(Double(FitNumbers.WORKING_BASE_BYTES) * max(1, Double(info.embeddingLength) / FitNumbers.WIDE)) + context * FitNumbers.BATCH_SLOTS * cell
    }

    static func contextSteps(upTo limit: Int) -> [Int]
    {
        if limit <= 0 { return [] }
        if limit < MINIMUM_CONTEXT { return [limit] }
        var steps: [Int] = []
        var value = MINIMUM_CONTEXT
        while value <= limit
        {
            steps.append(value)
            value *= 2
        }
        if steps.last != limit { steps.append(limit) }
        return steps
    }

    static func layout(of info: GGUFInfo) -> GGUFLayout
    {
        if let layout = info.layout, layout.totalBytes > 0, layout.blockBytes.count >= info.blockCount { return layout }
        return GGUFLayout.even(fileBytes: info.weightBytes, blocks: info.blockCount,
                               expertShare: info.isMixtureOfExperts ? FitNumbers.FALLBACK_EXPERT_SHARE : 0)
    }

    //Layers count like --n-gpu-layers: the output layer first, then blocks from the last one back
    //cpuExpertLayers is --n-cpu-moe, counted from the first layer
    static func estimate(info: GGUFInfo, contextLength: Int, gpuLayers: Int, budget: MemoryBudget,
                         cpuExpertLayers: Int = 0, flashAttention: Bool = true, drafting: Bool = false) -> LoadEstimate
    {
        let tuning = budget.tuning[info.architecture]
        let layout = self.layout(of: info)
        let blocks = max(layout.blockBytes.count, 1)
        let totalLayers = max(info.offloadableLayers, 1)
        let layers = budget.processorOnly ? 0 : min(max(gpuLayers, 0), totalLayers)
        let expertLayers = layout.expertBytes.filter { $0 > 0 }.count
        let keptExperts = expertLayers == 0 ? 0 : min(max(cpuExpertLayers, 0), blocks)
        let context = UInt64(max(contextLength, 0))

        let cardBlocks = min(max(layers - 1, 0), blocks)
        let firstCardBlock = blocks - cardBlocks
        var gpuWeights: UInt64 = layers > 0 ? layout.outputBytes : 0
        var expertsInMemory: UInt64 = 0
        for block in firstCardBlock..<blocks where block < layout.blockBytes.count
        {
            var bytes = layout.blockBytes[block]
            if block < keptExperts
            {
                bytes -= min(bytes, layout.expertBytes[block])
                expertsInMemory += layout.expertBytes[block]
            }
            gpuWeights += bytes
        }
        let weights = max(info.weightBytes, layout.totalBytes)
        let ramWeights = weights > gpuWeights ? weights - gpuWeights : 0
        //The engine's own measurement beats the general sums
        let cacheLayers = UInt64(max(info.blockCount, 1))
        let sumOfWorking = workingBytes(info, contextLength: contextLength, flashAttention: flashAttention, rule: budget.workingRule)
        let sumOfCache = CacheShape.layers(info, contextLength: contextLength, drafting: drafting)
        let learned = info.correction(context: contextLength, step: Int(FitNumbers.BATCH_SLOTS), flash: flashAttention, drafting: drafting,
                                      cache: sumOfCache.reduce(0, +), working: sumOfWorking)
        let saved = savedBytes(info, contextLength: contextLength)
        var (cache, gpuCache): (UInt64, UInt64)
        if let measured = tuning?.cacheBytesPerToken
        {
            cache = measured * context + (tuning?.cacheFixedBytes ?? 0)
            gpuCache = cache / cacheLayers * UInt64(cardBlocks) + (UInt64(cardBlocks) >= cacheLayers ? cache % cacheLayers : 0)
        }
        else
        {
            let each = sumOfCache.map { UInt64(Double($0) * learned.cache) }
            cache = each.reduce(0, +)
            gpuCache = each.suffix(cardBlocks).reduce(0, +)
        }
        let working = tuning?.workingBytes(contextLength: contextLength) ?? UInt64(Double(sumOfWorking) * learned.working)
        let gpuWorking = layers > 0 ? working + (drafting ? (tuning?.draftCardBytes ?? 0) : 0) : 0
        let ramWorking = cardBlocks < blocks ? working : 0 //Layers on the processor need their own buffer

        var gpu = gpuWeights + gpuCache + gpuWorking
        var ram = ramWeights + (cache - gpuCache) + ramWorking + saved + FitNumbers.HOST_OVERHEAD_BYTES + budget.setAsideBytes
        if budget.unified
        {
            gpu = weights + cache + working + saved + FitNumbers.HOST_OVERHEAD_BYTES + budget.setAsideBytes
            ram = gpu
        }

        var estimate = LoadEstimate(contextLength: contextLength, gpuLayers: layers, totalLayers: totalLayers,
                                    weightsBytes: weights, contextBytes: cache, overheadBytes: working + saved + FitNumbers.HOST_OVERHEAD_BYTES,
                                    gpuBytes: gpu, ramBytes: ram, verdict: .fitsOnGPU)
        estimate.cpuExpertLayers = keptExperts
        estimate.expertLayers = expertLayers
        estimate.flashAttention = flashAttention
        estimate.gpuWeightsBytes = budget.unified ? weights : gpuWeights
        estimate.gpuContextBytes = budget.unified ? cache : gpuCache
        estimate.gpuWorkingBytes = gpuWorking
        estimate.ramWeightsBytes = budget.unified ? 0 : ramWeights
        estimate.unified = budget.unified
        estimate.drafting = drafting
        estimate.figureSource = tuning?.source ?? ""

        if layers == 0 { estimate.strategy = .processorOnly }
        else if layers < totalLayers { estimate.strategy = .splitLayers }
        else if expertsInMemory > 0 { estimate.strategy = .expertsInMemory }
        else { estimate.strategy = .allOnCard }

        if budget.unified
        {
            if gpu > budget.gpuBytes
            {
                estimate.verdict = .tooBig
                estimate.notes.append("Needs about \(ByteText.string(gpu)) but this Mac can spare about \(ByteText.string(budget.gpuBytes)).")
            }
            else if estimate.strategy != .allOnCard
            {
                estimate.verdict = .partlyOnCPU
            }
        }
        else if layers > 0, gpu > budget.gpuBytes
        {
            //Asking the card for more than it has is what ruins the speed
            estimate.verdict = .tooBig
            estimate.notes.append("Needs about \(ByteText.string(gpu)) of graphics memory but only \(ByteText.string(budget.gpuBytes)) is free to use, so it would be very slow.")
        }
        else if ram > budget.ramLimitBytes
        {
            estimate.verdict = .tooBig
            estimate.notes.append("Needs about \(ByteText.string(ram)) of memory, more than this Mac can spare.")
        }
        else if estimate.strategy != .allOnCard
        {
            estimate.verdict = .partlyOnCPU
        }
        //Past this context the card runs out without giving any error
        if estimate.verdict != .tooBig, estimate.strategy == .expertsInMemory, !budget.unified,
           let most = tuning?.maxContextExpertsInMemory, contextLength > most
        {
            estimate.verdict = .tooBig
            estimate.notes.append("With the experts in memory, this graphics card was measured to hold a context of up to \(most) tokens for this model. Speed would collapse beyond that.")
        }

        if estimate.verdict != .tooBig
        {
            switch estimate.strategy
            {
            case .allOnCard:
                break
            case .expertsInMemory:
                let which = keptExperts >= expertLayers ? "all the expert weights" : "the expert weights of the first \(keptExperts) layers"
                estimate.notes.append("This is a mixture-of-experts model. Every layer runs on the graphics card, and \(which) (\(ByteText.string(expertsInMemory))) stay in normal memory, where only the few experts each token needs are read.")
            case .splitLayers:
                estimate.notes.append("\(totalLayers - layers) of \(totalLayers) layers run on the processor, so replies will be slower.")
                if !budget.unified
                {
                    estimate.notes.append("A split like this is only a little faster than the processor alone. Where a smaller context would let every layer fit on the graphics card, that is several times faster.")
                }
            case .tiered, .fromDisk, .mostlyOnChip: break
            case .processorOnly, .processorPreferred:
                estimate.notes.append(budget.processorOnly ? "This Mac has no graphics card that the engine can use, so the model runs on the processor."
                                                           : "Nothing is on the graphics card, so the model runs on the processor.")
            }
        }
        if info.contextLength > 0, contextLength > info.contextLength
        {
            estimate.notes.append("The model was trained with a context of \(info.contextLength) tokens. Going past it usually gives worse answers.")
        }
        return estimate
    }

    //The first layers of a model without experts run on the processor, the rest on the graphics chip
    static func mostlyOnChip(info: GGUFInfo, contextLength: Int, budget: MemoryBudget, flashAttention: Bool, drafting: Bool) -> LoadEstimate
    {
        var apart = budget
        (apart.unified, apart.gpuBytes) = (false, budget.gpuBytes - min(FitNumbers.HOST_OVERHEAD_BYTES, budget.gpuBytes))
        let layout = layout(of: info)
        let all = max(info.offloadableLayers, 1)
        //While reading a prompt the engine copies the processor's weights to the chip, one tensor at a time
        let copied = layout.largestBytes > 0 ? layout.largestBytes : layout.blockBytes.max() ?? 0
        var estimate = self.estimate(info: info, contextLength: contextLength, gpuLayers: all, budget: apart, flashAttention: flashAttention, drafting: drafting)
        for left in 1..<max(all, 2)
        {
            estimate = self.estimate(info: info, contextLength: contextLength, gpuLayers: all - left, budget: apart, flashAttention: flashAttention, drafting: drafting)
            if estimate.gpuBytes + copied <= apart.gpuBytes { break }
        }
        estimate.gpuBytes += copied
        estimate.gpuWorkingBytes += copied
        estimate.overheadBytes += copied
        estimate.copiedBytes = copied
        let fits = estimate.gpuBytes <= apart.gpuBytes
        (estimate.unified, estimate.strategy) = (true, .mostlyOnChip)
        estimate.ramBytes += estimate.gpuBytes
        estimate.verdict = fits && estimate.ramBytes <= budget.sharedLimitBytes ? .partlyOnCPU : .tooBig
        estimate.notes = ["With its chat this model needs more than the graphics chip may use, so the processor does part of the work. It takes most of this Mac's memory, so close other big apps while you use it."]
        return estimate
    }

    //The model file is only ever read, so macOS never has to write any of it back to the SSD
    //All the memory for the load, and the most of it that may hold experts
    static func diskRoom(_ budget: MemoryBudget) -> (limit: UInt64, most: UInt64)
    {
        let rest = budget.ramBytes > FitNumbers.DISK_LEAVES_BYTES ? budget.ramBytes - FitNumbers.DISK_LEAVES_BYTES : 0
        return (min(budget.ramBytes / 100 * FitNumbers.DISK_SHARE_PERCENT, budget.gpuBytes), max(budget.ramBytes / 100 * FitNumbers.DISK_KEPT_PERCENT, rest))
    }

    //What it takes more when the graphics chip reads the prompts
    static func chipReadingBytes(contextLength: Int, working: (Int) -> UInt64) -> UInt64
    {
        let measured = working(FitNumbers.CHIP_READING_CONTEXT)
        return FitNumbers.CHIP_READING_BYTES + max(working(contextLength), measured) - measured
    }

    //Checked with Qwen4 only, and never together with a picture reader
    static func chipReads(_ info: GGUFInfo, budget: MemoryBudget) -> Bool
    {
        FitNumbers.DISK_TRIED.contains(info.architecture) && budget.setAsideBytes == 0 && !info.hasFailed(.graphics)
    }

    static func fromDisk(info: GGUFInfo, contextLength: Int, budget: MemoryBudget, flashAttention: Bool) -> LoadEstimate
    {
        var estimate = self.estimate(info: info, contextLength: contextLength, gpuLayers: 0, budget: budget, flashAttention: flashAttention)
        let layout = layout(of: info)
        let experts = layout.totalExpertBytes - min(layout.chunkExpertBytes, layout.totalExpertBytes)
        let steps = UInt64(FitNumbers.DISK_READING_STEP) / FitNumbers.BATCH_SLOTS
        let base = workingBytes(info, contextLength: 0, flashAttention: flashAttention)
        func sumOfWorking(_ context: Int) -> UInt64 { base + (workingBytes(info, contextLength: context, flashAttention: flashAttention) - base) * steps }
        //The part to keep was measured with every layer counted, so the finer sums are not used here
        func sumOfCache(_ context: Int) -> UInt64 { CacheShape.bytes(info, contextLength: context, step: FitNumbers.DISK_READING_STEP, countingAll: true) }
        let learned = FitNumbers.DISK_TRIED.contains(info.architecture) ? (cache: 1, working: 1)
                      : info.correction(context: contextLength, step: FitNumbers.DISK_READING_STEP, flash: flashAttention, drafting: false,
                                        cache: sumOfCache(contextLength), working: sumOfWorking(contextLength))
        let saved = savedBytes(info, contextLength: contextLength)
        estimate.contextBytes = UInt64(Double(sumOfCache(contextLength)) * max(learned.cache, 1))
        let working = UInt64(Double(sumOfWorking(contextLength)) * max(learned.working, 1))
        estimate.chipReadsFrom = chipReads(info, budget: budget) ? budget.chipReadsFrom : 0
        estimate.chipReadingBytes = estimate.chipReadsFrom > 0 ? chipReadingBytes(contextLength: contextLength, working: sumOfWorking) : 0
        let used = info.sharedRead + layout.chunkExpertBytes + estimate.contextBytes + working + estimate.chipReadingBytes + saved + FitNumbers.HOST_OVERHEAD_BYTES + budget.setAsideBytes
        let (room, most) = diskRoom(budget)
        let limit = min(room, info.memoryCeiling ?? room)
        let least = min(max(FitNumbers.DISK_LEAST_BYTES, experts / FitNumbers.DISK_LEAST_PART), experts)
        let kept = min(limit > used ? limit - used : 0, experts, most) / MemoryBudget.MEGABYTE * MemoryBudget.MEGABYTE

        estimate.strategy = .fromDisk
        estimate.keptBytes = kept
        estimate.readingStep = FitNumbers.DISK_READING_STEP
        estimate.weightsBytes = info.sharedRead + layout.chunkExpertBytes + kept
        estimate.overheadBytes = working + estimate.chipReadingBytes + saved + FitNumbers.HOST_OVERHEAD_BYTES
        estimate.gpuBytes = used + kept
        estimate.ramBytes = used + kept
        if kept < least, estimate.chipReadsFrom > 0
        {
            var without = budget
            without.chipReadsFrom = 0
            return fromDisk(info: info, contextLength: contextLength, budget: without, flashAttention: flashAttention)
        }
        if kept < least
        {
            estimate.verdict = .tooBig
            estimate.notes = [used + least > limit ? "Even reading parts of it from the SSD, it needs about \(ByteText.string(used + least)) of memory and this Mac can spare about \(ByteText.string(limit))."
                                                   : "This Mac could keep only \(ByteText.string(kept)) of its \(ByteText.string(experts)) of experts in memory. Nearly every word would wait for the SSD."]
            return estimate
        }
        estimate.verdict = .partlyOnCPU
        estimate.notes = ["This model is bigger than the memory this Mac can give it. Localise keeps \(ByteText.string(kept)) of its experts in memory and reads the others from the SSD when they are needed. It only reads the model and never writes to it, and reading does not wear an SSD the way writing does.",
                          "Long messages and documents take a while to read. If other apps need the memory, Localise gives some back and replies get slower."]
        if budget.setAsideBytes > 0, budget.chipReadsFrom > 0, FitNumbers.DISK_TRIED.contains(info.architecture) { estimate.notes.append("It reads long messages about three times faster with pictures switched off.") }
        if !FitNumbers.DISK_TRIED.contains(info.architecture), info.speed(estimate) == nil { estimate.notes.append("Its speed has not been measured with this kind of model yet, so it is a guess until the first replies.") }
        return estimate
    }

    //The picture reader only goes on the card if there is room left after the model
    static func plan(info: GGUFInfo, budget: MemoryBudget, preferredContext: Int = DEFAULT_PREFERRED_CONTEXT,
                     choices: LoadChoices = .automatic) -> LoadEstimate
    {
        guard let reader = choices.pictures else { return planText(info: info, budget: budget, preferredContext: preferredContext, choices: choices) }

        var tuning = budget.pictures
        var flash = choices.flashAttention
        var estimate = LoadEstimate(contextLength: 0, gpuLayers: 0, totalLayers: 0, weightsBytes: 0, contextBytes: 0, overheadBytes: 0,
                                    gpuBytes: 0, ramBytes: 0, verdict: .tooBig)
        var pictures = PicturePlan(path: reader.url.path, fileBytes: reader.sizeBytes, workingBytes: 0, onCard: false, maxTokens: 0)
        for _ in 0..<3
        {
            pictures.maxTokens = tuning.fullTokens
            pictures.sizes = PictureSizes(tuning: tuning, reader: reader)
            pictures.workingBytes = tuning.working(for: reader, flashAttention: flash)
            var rest = budget
            rest.setAsideBytes = pictures.totalBytes
            estimate = planText(info: info, budget: rest, preferredContext: preferredContext, choices: choices)
            let engine = estimate.companion?.budget.pictures ?? budget.pictures
            if engine == tuning, estimate.flashAttention == flash { break }
            tuning = engine
            flash = estimate.flashAttention
        }
        if estimate.verdict == .tooBig
        {
            //Better the model without pictures than no model
            var plain = planText(info: info, budget: budget, preferredContext: preferredContext, choices: choices)
            plain.picturesLeftOut = "There is no room in memory for its picture file as well (\(ByteText.string(pictures.totalBytes)))."
            return plain
        }

        if budget.unified
        {
            pictures.onCard = tuning.onCard
            pictures.reason = "It shares this Mac's one pool of memory with the model."
        }
        else if budget.processorOnly || estimate.strategy.nothingOnCard
        {
            pictures.reason = "Nothing is on the graphics card for this load, so pictures are read on the processor."
        }
        else if estimate.strategy == .tiered
        {
            pictures.reason = "This way of running fills the graphics card with experts on purpose, so pictures are read on the processor."
        }
        else if !tuning.onCard
        {
            pictures.reason = "This engine reads pictures on the processor."
        }
        else if estimate.gpuBytes + pictures.totalBytes > (estimate.companion?.budget ?? budget).gpuBytes
        {
            pictures.reason = "The model leaves too little room on the graphics card, so pictures are read on the processor."
        }
        else
        {
            pictures.onCard = true
            pictures.reason = "The graphics card has room for it beside the model."
            estimate.gpuBytes += pictures.totalBytes
            estimate.ramBytes -= min(pictures.totalBytes, estimate.ramBytes)
        }
        estimate.pictures = pictures
        return estimate
    }

    private static func planText(info: GGUFInfo, budget: MemoryBudget, preferredContext: Int, choices: LoadChoices) -> LoadEstimate
    {
        var estimate = startingPlan(info: info, budget: budget, preferredContext: preferredContext, choices: choices)
        //The user's choice stands, but say why it may be slower
        if estimate.layoutID.isEmpty, prefersProcessor(info, budget), estimate.gpuLayers > 0, estimate.strategy != .allOnCard
        {
            estimate.notes.append(cardWarning(info, budget))
        }
        if let withheld = withheldChoice(info: info, budget: budget, choices: choices) { estimate.notes.append(withheld.note) }
        if estimate.verdict == .tooBig { estimate.advice = SizeAdvice.words(info: info, budget: budget, preferredContext: preferredContext, choices: choices, shown: estimate) }
        share(&estimate, info: info, budget: budget)
        return estimate
    }

    //What the plan leaves goes to saved points of the open chat first, then to the chats that are not open
    private static func share(_ estimate: inout LoadEstimate, info: GGUFInfo, budget: MemoryBudget)
    {
        let limit = estimate.strategy == .fromDisk ? diskRoom(budget).limit : estimate.pool(budget).limit
        let tight = estimate.strategy == .fromDisk || estimate.strategy == .mostlyOnChip
        var room = estimate.verdict != .tooBig && limit > estimate.ramBytes ? limit - estimate.ramBytes : 0
        let point = CacheShape.point(info, contextLength: estimate.contextLength)
        if point > 0
        {
            let more = min(UInt64(FitNumbers.POINTS_MOST - FitNumbers.POINTS_LEAST), room / 2 / point)
            estimate.savedPoints = FitNumbers.POINTS_LEAST + Int(more)
            room -= more * point
        }
        let spare = tight || room < FitNumbers.SPARE_LEAST_BYTES ? 0 : min(room, FitNumbers.SPARE_MOST_BYTES)
        estimate.spareBytes = spare / MemoryBudget.MEGABYTE * MemoryBudget.MEGABYTE
    }

    //The points that every plan has room for
    static func savedBytes(_ info: GGUFInfo, contextLength: Int) -> UInt64
    {
        CacheShape.point(info, contextLength: contextLength) * UInt64(FitNumbers.POINTS_LEAST)
    }

    static func withheldChoice(info: GGUFInfo, budget: MemoryBudget, choices: LoadChoices) -> WithheldLayout?
    {
        guard let id = choices.layering, choices.gpuLayers == nil, choices.cpuExpertLayers == nil,
              info.isMixtureOfExperts, !budget.unified, !budget.processorOnly else { return nil }
        return withheld(for: info, budget: budget).first { $0.id == id }
    }

    static func withheld(for info: GGUFInfo, budget: MemoryBudget) -> [WithheldLayout]
    {
        guard info.isMixtureOfExperts, !budget.unified, !budget.processorOnly else { return [] }
        return budget.tuning(for: info)?.withheld ?? []
    }

    static func prefersProcessor(_ info: GGUFInfo, _ budget: MemoryBudget) -> Bool
    {
        guard info.isMixtureOfExperts, !budget.unified, !budget.processorOnly else { return false }
        if let usual = defaultLayout(for: info, budget: budget) { return usual.strategy == .processor }
        return budget.tuning[info.architecture]?.preferProcessor == true || budget.expertTuning?.preferProcessor == true
    }

    //Only a kind of model that was measured gets the measured words
    static func processorText(_ info: GGUFInfo, _ budget: MemoryBudget) -> String
    {
        budget.tuning[info.architecture] != nil ? FitNumbers.PROCESSOR_PREFERRED_TEXT : FitNumbers.SPLIT_EXPERTS_TEXT
    }

    static func cardWarning(_ info: GGUFInfo, _ budget: MemoryBudget) -> String
    {
        budget.tuning[info.architecture] != nil ? FitNumbers.CARD_OVERRIDE_WARNING
            : "An expert model that shares its work with a graphics card like this one tends to stall for seconds at a time. Left on Auto it runs on the processor alone."
    }

    static func layouts(for info: GGUFInfo, budget: MemoryBudget) -> [LayoutTuning]
    {
        guard info.isMixtureOfExperts, !budget.unified, !budget.processorOnly else { return [] }
        return (budget.tuning(for: info)?.layouts ?? []).filter { $0.requiresMetadata.isEmpty || info.count(ofKey: $0.requiresMetadata) >= 1 }
    }

    static func defaultLayout(for info: GGUFInfo, budget: MemoryBudget) -> LayoutTuning?
    {
        guard let id = budget.tuning[info.architecture]?.defaultLayout, !id.isEmpty else { return nil }
        return layouts(for: info, budget: budget).first { $0.id == id }
    }

    //A layer count or expert placement set by hand turns the layering off
    static func layoutInUse(info: GGUFInfo, budget: MemoryBudget, choices: LoadChoices) -> (layout: LayoutTuning, chosen: Bool)?
    {
        if choices.gpuLayers != nil || choices.cpuExpertLayers != nil { return nil }
        if let id = choices.layering, let layout = layouts(for: info, budget: budget).first(where: { $0.id == id }) { return (layout, true) }
        return defaultLayout(for: info, budget: budget).map { ($0, false) }
    }

    //Uses the largest reading step that leaves the tier enough room
    static func estimate(info: GGUFInfo, contextLength: Int, budget main: MemoryBudget, layering: LayoutTuning,
                         flashAttention: Bool = true, drafting: Bool = false) -> LoadEstimate
    {
        let usual = Int(FitNumbers.BATCH_SLOTS)
        func attempt(_ step: Int) -> LoadEstimate?
        {
            estimate(info: info, contextLength: contextLength, budget: main, layering: layering, step: step, flashAttention: flashAttention, drafting: drafting)
        }
        var best: LoadEstimate?
        for (step, leaves) in layering.choosesReadingStep ? FitNumbers.READING_STEPS : [(tokens: usual, leaves: UInt64(0))]
        {
            guard var found = attempt(step) else { continue }
            if step != usual, found.verdict != .tooBig { found.readingStep = step }
            if found.verdict != .tooBig, found.tierBytes >= leaves { best = found; break }
            if let known = best, known.tierBytes >= found.tierBytes { continue }
            best = found
        }
        return best ?? attempt(usual)!
    }

    //nil when this step was not measured
    private static func estimate(info: GGUFInfo, contextLength: Int, budget main: MemoryBudget, layering: LayoutTuning, step: Int,
                                 flashAttention: Bool, drafting: Bool) -> LoadEstimate?
    {
        var budget = layering.companion?.budget ?? main
        budget.setAsideBytes = main.setAsideBytes
        var info = info
        if step != Int(FitNumbers.BATCH_SLOTS)
        {
            if let known = budget.tuning[info.architecture], !known.workingBytesByContext.isEmpty
            {
                guard let slower = known.reading(step: step) else { return nil }
                budget.tuning[info.architecture] = slower
            }
            else if !layering.estimatesMemory { return nil }
        }
        if layering.estimatesMemory
        {
            //Nobody measured this model, so use the high estimate from its file
            budget.tuning[info.architecture] = ExpertEstimate.complete(budget.tuning[info.architecture], info: info, contextLength: contextLength, flashAttention: flashAttention, step: step)
            info = ExpertEstimate.cautious(info)
        }
        let totalLayers = max(info.offloadableLayers, 1)
        let tables = layout(of: info)
        let blocks = max(tables.blockBytes.count, 1)
        let onCard = layering.strategy != .processor
        var estimate = self.estimate(info: info, contextLength: contextLength, gpuLayers: onCard ? totalLayers : 0, budget: budget,
                                     cpuExpertLayers: onCard ? blocks : 0, flashAttention: flashAttention, drafting: drafting)
        estimate.layoutID = layering.id
        estimate.layoutName = layering.name
        estimate.layering = layering
        switch layering.strategy
        {
        case .processor:
            if main.tuning[info.architecture]?.defaultLayout == layering.id { estimate.strategy = .processorPreferred }
        case .expertsInMemory:
            break
        case .tiered:
            estimate.strategy = .tiered
            guard estimate.verdict != .tooBig else { break }
            //What the card has left, less a margin
            let used = estimate.gpuBytes + FitNumbers.TIER_MARGIN_BYTES
            var tier = budget.gpuBytes > used ? budget.gpuBytes - used : 0
            if let limit = layering.tierLimitBytes { tier = min(tier, limit) }
            let experts = tables.expertBytes.reduce(0, +)
            if experts > 0 { tier = min(tier, experts) }
            if let exact = layering.tierBytes
            {
                if exact > tier
                {
                    estimate.verdict = .tooBig
                    estimate.notes = ["This layering keeps \(ByteText.string(exact)) of experts on the graphics card, and only \(ByteText.string(tier)) is free there at this context."]
                    tier = exact
                }
                else { tier = exact }
            }
            else if tier < FitNumbers.TIER_MINIMUM_BYTES
            {
                estimate.verdict = .tooBig
                estimate.notes = ["The graphics card has too little memory left at this context to keep any experts on it."]
                tier = 0
            }
            tier = tier / MemoryBudget.MEGABYTE * MemoryBudget.MEGABYTE
            estimate.tierBytes = tier
            estimate.gpuBytes += tier
            estimate.gpuWeightsBytes += tier
        }
        if estimate.verdict != .tooBig
        {
            estimate.notes = [layering.explanation].filter { !$0.isEmpty }
            if layering.strategy == .tiered, contextLength > FitNumbers.LONG_CONTEXT, estimate.tierBytes < min(FitNumbers.TIER_SMALL_BYTES, tables.expertBytes.reduce(0, +)) { estimate.notes.append(FitNumbers.LONG_CONTEXT_TEXT) }
        }
        else if layering.untested { estimate.notes.append(layering.explanation) }
        return estimate
    }

    //In steps of 1,024, nil when not even the shortest fits
    private static func longest(_ plan: (Int) -> LoadEstimate, below limit: Int) -> Int?
    {
        var (fits, fails) = (MINIMUM_CONTEXT / 1024, limit / 1024)
        guard fails > fits, plan(fits * 1024).verdict != .tooBig else { return nil }
        while fails - fits > 1
        {
            let middle = (fits + fails) / 2
            if plan(middle * 1024).verdict == .tooBig { fails = middle } else { fits = middle }
        }
        return fits * 1024
    }

    //Remembered failures choose a smaller start. When nothing is left that way, they are not listened to
    private static func startingPlan(info: GGUFInfo, budget: MemoryBudget, preferredContext: Int, choices: LoadChoices) -> LoadEstimate
    {
        var fresh = info
        fresh.past.removeAll { $0.failure != nil }
        let usual = planned(info: fresh, budget: budget, preferredContext: preferredContext, choices: choices)
        guard let note = info.lessonLearned else { return usual }
        var smaller = planned(info: info, budget: budget, preferredContext: preferredContext, choices: choices)
        if smaller.verdict == .tooBig { smaller = usual }
        else if smaller == usual, info.tried.isEmpty { return usual }
        if smaller.verdict != .tooBig, !info.tried.isEmpty || smaller != usual { smaller.notes.append(note) }
        return smaller
    }

    private static func planned(info: GGUFInfo, budget: MemoryBudget, preferredContext: Int, choices: LoadChoices) -> LoadEstimate
    {
        let totalLayers = max(info.offloadableLayers, 1)
        let blocks = max(layout(of: info).blockBytes.count, 1)
        //Never more than the model was trained for
        var wanted = max(preferredContext, MINIMUM_CONTEXT)
        if info.contextLength > 0 { wanted = min(wanted, info.contextLength) }
        var contexts: [Int] = choices.contextLength.map { [$0] } ?? Array(contextSteps(upTo: wanted).reversed())
        //A length set by hand is only shortened when it has run out of memory before
        if let asked = choices.contextLength, info.hasFailed(.memory) { contexts += contextSteps(upTo: asked).reversed().filter { $0 < asked } }
        let smallest = contexts.last ?? MINIMUM_CONTEXT
        let fixedExperts = choices.cpuExpertLayers

        func allowed(_ estimate: LoadEstimate) -> LoadEstimate
        {
            guard estimate.verdict != .tooBig, info.ruledOut(estimate) else { return estimate }
            var result = estimate
            (result.verdict, result.notes) = (.tooBig, ["Opening it this way did not work just now."])
            return result
        }
        func attempt(_ context: Int, _ layers: Int, _ experts: Int) -> LoadEstimate
        {
            allowed(FitCalculator.estimate(info: info, contextLength: context, gpuLayers: layers, budget: budget,
                                           cpuExpertLayers: experts, flashAttention: choices.flashAttention, drafting: choices.drafting))
        }
        func reduced(_ estimate: LoadEstimate, why: String) -> LoadEstimate
        {
            var result = estimate
            if choices.contextLength == nil, estimate.contextLength < wanted
            {
                result.notes.append("Context reduced to \(estimate.contextLength) tokens \(why).")
                if estimate.contextLength < min(FitNumbers.CONTEXT_WORTH_HAVING, wanted) { result.notes.append("That is only a short chat. A smaller file of the same model would leave more room.") }
            }
            return result
        }

        if budget.processorOnly
        {
            for context in contexts
            {
                let estimate = attempt(context, 0, 0)
                if estimate.verdict != .tooBig { return reduced(estimate, why: "so the model fits in memory") }
            }
            return attempt(smallest, 0, 0)
        }

        //The user's layering is used first, the default only once the whole model did not fit
        let inUse = layoutInUse(info: info, budget: budget, choices: choices)
        func layered(_ context: Int, _ layering: LayoutTuning) -> LoadEstimate
        {
            let other = layering.companion
            return allowed(FitCalculator.estimate(info: info, contextLength: context, budget: budget, layering: layering,
                                                  flashAttention: other?.engine.flashAttention(choice: choices.flashChoice) ?? choices.flashAttention,
                                                  drafting: other?.drafts(info, wanted: choices.draftingWanted) ?? choices.drafting))
        }
        func laidOut(_ layering: LayoutTuning) -> LoadEstimate?
        {
            for context in contexts
            {
                let estimate = layered(context, layering)
                if estimate.verdict == .tooBig { continue }
                return reduced(estimate, why: layering.strategy == .processor ? "so the model fits in memory" : "so this layering fits on the graphics card")
            }
            return nil
        }
        if let inUse, inUse.chosen
        {
            //Return it even when it does not fit, so the numbers can say why
            if let estimate = laidOut(inUse.layout) { return estimate }
            var estimate = layered(smallest, inUse.layout)
            if inUse.layout.strategy == .tiered, let most = longest({ layered($0, inUse.layout) }, below: smallest)
            {
                estimate.notes.append("The longest context that fits with \(inUse.layout.name) is about \(most.formatted(.number.locale(Locale(identifier: "en_GB")))) tokens. For a longer one, run the model on the processor.")
            }
            return estimate
        }

        if let layers = choices.gpuLayers
        {
            let expertOptions = fixedExperts.map { [$0] } ?? (info.isMixtureOfExperts && !budget.unified ? [0, blocks] : [0])
            for context in contexts
            {
                for experts in expertOptions
                {
                    let estimate = attempt(context, layers, experts)
                    if estimate.verdict != .tooBig { return reduced(estimate, why: "so this many layers fit on the graphics card") }
                }
            }
            return attempt(smallest, layers, expertOptions.last ?? 0)
        }

        func whole(_ contexts: [Int]) -> LoadEstimate?
        {
            for context in contexts
            {
                let estimate = attempt(context, totalLayers, fixedExperts ?? 0)
                if estimate.verdict != .tooBig { return reduced(estimate, why: budget.unified ? "so the whole model fits in memory" : "so the whole model stays on the graphics card") }
            }
            return nil
        }
        let canReadExperts = budget.unified && budget.readsExperts && info.isMixtureOfExperts && layout(of: info).totalExpertBytes > 0
        func disk(_ context: Int) -> LoadEstimate { allowed(fromDisk(info: info, contextLength: context, budget: budget, flashAttention: choices.flashAttention)) }
        let worthHaving = contexts.filter { $0 >= min(FitNumbers.CONTEXT_WORTH_HAVING, contexts[0]) }
        let canShare = FitNumbers.SHARE_ON_APPLE && budget.unified && !info.isMixtureOfExperts
        if canShare
        {
            //A few layers on the processor cost less than a very short chat
            if let estimate = whole(contexts.filter { $0 >= min(DEFAULT_PREFERRED_CONTEXT, contexts[0]) }) { return estimate }
            for context in worthHaving
            {
                let estimate = allowed(mostlyOnChip(info: info, contextLength: context, budget: budget, flashAttention: choices.flashAttention, drafting: choices.drafting))
                if estimate.verdict != .tooBig { return reduced(estimate, why: "so the model fits in memory") }
            }
        }
        if let estimate = whole(canReadExperts ? worthHaving : contexts) { return estimate }

        if let inUse, let estimate = laidOut(inUse.layout) { return estimate }

        //The engine measured this kind of model as faster on the processor alone
        if fixedExperts == nil, prefersProcessor(info, budget)
        {
            for context in worthHaving
            {
                var estimate = attempt(context, 0, 0)
                if estimate.verdict == .tooBig { continue }
                estimate.strategy = .processorPreferred
                estimate.notes = [processorText(info, budget) + "."]
                return reduced(estimate, why: "so the model fits in memory")
            }
        }

        //Every layer on the card, with the experts in normal memory
        if fixedExperts == nil, info.isMixtureOfExperts, !budget.unified
        {
            for context in contexts
            {
                var best = attempt(context, totalLayers, blocks)
                if best.verdict == .tooBig { continue }
                var kept = blocks - 1
                while FitNumbers.EXPERTS_FILL_CARD, kept >= 0
                {
                    let estimate = attempt(context, totalLayers, kept)
                    if estimate.verdict == .tooBig { break }
                    if estimate.strategy == .expertsInMemory { best = estimate }
                    kept -= 1
                }
                return reduced(best, why: "so every layer stays on the graphics card")
            }
        }

        //Expert models are not split like this, they go to the processor whole
        if !budget.unified
        {
            let experts = fixedExperts ?? 0
            for context in contexts
            {
                var layers = FitNumbers.SPLIT_DENSE_MODELS && !info.isMixtureOfExperts ? totalLayers - 1 : 0
                while layers >= 0
                {
                    let estimate = attempt(context, layers, experts)
                    if estimate.verdict != .tooBig { return reduced(estimate, why: "so the model fits in memory") }
                    layers -= 1
                }
            }
        }

        func processorAlone() -> LoadEstimate?
        {
            for context in contexts
            {
                var estimate = attempt(context, 0, 0)
                estimate.avoidsGraphics = true
                if estimate.verdict != .tooBig { return reduced(estimate, why: "so the model fits in memory") }
            }
            return nil
        }
        let graphicsFailed = info.hasFailed(.graphics)
        if budget.unified, graphicsFailed, let estimate = processorAlone() { return estimate }
        if canReadExperts
        {
            for context in contexts
            {
                var estimate = disk(context)
                estimate.avoidsGraphics = graphicsFailed
                if estimate.verdict != .tooBig { return reduced(estimate, why: "so enough of the model stays in memory") }
            }
            if let estimate = whole(contexts) { return estimate }
        }
        //The processor needs nothing from the graphics chip, and macOS can let go of the file's pages
        if budget.unified, info.hasFailed(.memory), let estimate = processorAlone() { return estimate }

        //Nothing fits. What is returned is what "Open anyway" would do, so it has to be the way that harms the Mac least
        if canReadExperts
        {
            let estimate = fromDisk(info: info, contextLength: smallest, budget: budget, flashAttention: choices.flashAttention)
            if estimate.verdict == .tooBig, estimate.keptBytes >= FitNumbers.DISK_LEAST_BYTES / 4 { return estimate }
        }
        var estimate = attempt(smallest, budget.unified ? totalLayers : 0, 0)
        if budget.unified, estimate.gpuBytes > budget.ramBytes / 100 * FitNumbers.FAR_TOO_BIG_PERCENT
        {
            let notes = estimate.notes
            estimate = attempt(smallest, 0, 0)
            (estimate.notes, estimate.avoidsGraphics) = (notes, true)
        }
        estimate.verdict = .tooBig
        return estimate
    }

    //Used for downloads, where the header is not known yet
    static func quickVerdict(fileBytes: UInt64, budget: MemoryBudget) -> FitVerdict
    {
        let extra = OVERHEAD_BYTES + 512 * 1024 * 1024 //Room for a 4096 token context
        let need = fileBytes + extra
        if need <= budget.gpuBytes { return .fitsOnGPU }
        if budget.unified { return .tooBig }
        if need <= budget.ramLimitBytes { return .partlyOnCPU }
        return .tooBig
    }
}

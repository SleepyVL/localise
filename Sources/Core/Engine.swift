import Foundation

//An engine is a folder with llama-server and an engine.json that describes it

struct EngineManifest: Codable, Equatable
{
    struct GPU: Codable, Equatable
    {
        var vramMB: Int?
        var reserveMB: Int?
        var safeBudgetMB: Int? //Wins over the two above
        var device: String? //The engine's own name for the card, such as "Vulkan0"
        var name: String?
    }

    var id: String
    var arch: String
    var backend: String
    var llamaCppVersion: String?
    var server: String //Relative to the engine folder unless it starts with /
    var env: [String: String]?
    var defaultArgs: [String]?
    var gpu: GPU?
    var notes: String?
    //Everything below is optional
    var flashAttention: String? //"on", "off", "auto" or "unsupported"
    var threads: Int?
    var cpuOnlyArgs: [String]? //Used instead of "--n-gpu-layers 0"
    var moeArgs: [String]?
    var llamaCppRelease: String?
    var bench: String?
    var name: Lenient<String>?
    var warmUp: Lenient<Bool>? //The first request after a load is slow, so the app makes a tiny one itself
    var onlyForLayouts: Lenient<Bool>? //Never chosen as the Mac's main engine
    //Keyed by general.architecture from the model file
    var architectures: Lenient<[String: Lenient<Architecture>]>?
    var expertModels: Lenient<Architecture>?
    var expertArchitectures: Lenient<ExpertArchitectures>?
    var moe: Lenient<MixtureOfExperts>?
    var reasoning: Lenient<Reasoning>?
    var pictures: Lenient<Pictures>?

    struct Architecture: Codable, Equatable
    {
        var kvBytesPerContextToken: Int?
        var contextFixedMB: Int?
        var computeMBByContext: [String: Int]?
        var computeMBByStep: [String: [String: Int]]?
        var maxContextExpertsInMemory: Int?
        var measuredOn: String?
        var preferredLayout: String?
        var draft: Draft?
        var moeCacheMB: Int?
        var moeCacheCpuShare: Double?
        var drafters: [JSONValue]?
        var layouts: Lenient<[Lenient<Layout>]>?
        var defaultLayout: Lenient<String>?
    }

    struct Layout: Codable, Equatable
    {
        var id: String?
        var name: String?
        var summary: String?
        var args: [String]?
        var env: [String: String]?
        var strategy: String? //"processor", "expertsInMemory" or "tiered"
        var cardMemoryMB: Int?
        var cardBudgetMB: Int?
        var requiresMetadata: String?
        var measured: String?
        var experimental: Bool?
        var engine: Lenient<String>?
    }

    struct Draft: Codable, Equatable
    {
        var type: String? //The value for --spec-type
        var args: [String]?
        var requiresMetadata: String?
        var nMax: Int?
        var cardMemoryMB: Int?
    }

    struct ExpertArchitectures: Codable, Equatable
    {
        var proven: Lenient<[String]>?
        var experimental: Lenient<[String]>?
    }

    struct Pictures: Codable, Equatable
    {
        var normalTokens: Int?
        var fullTokens: Int?
        var reservedTokens: Int? //The engine sets aside memory for this many, whatever it is told
        var onCard: Bool?
        var workingMB: Int?
        var measuredOn: String?
    }

    struct MixtureOfExperts: Codable, Equatable
    {
        var expertsOnCard: Bool?
        var maxThreads: String?
    }

    struct Reasoning: Codable, Equatable
    {
        var offRequestBody: JSONValue?
        var budgetRequestKey: String?
        var budgetMessageKey: String?
        var offArgs: [String]?
        var budgetArg: String?
    }
}

//A value of the wrong shape becomes nil, so one mistake does not lose the whole file
struct Lenient<Value: Codable & Equatable>: Codable, Equatable
{
    var value: Value?

    init(_ value: Value?)
    {
        self.value = value
    }

    init(from decoder: Decoder) throws
    {
        value = try? Value(from: decoder)
    }

    func encode(to encoder: Encoder) throws
    {
        var container = encoder.singleValueContainer()
        if let value { try container.encode(value) } else { try container.encodeNil() }
    }
}

enum EngineTuning
{
    //Flash attention is unreliable through Vulkan on the 2019 MacBook Pro's Radeon card
    static let FLASH_ATTENTION_OFF_BACKENDS: Set<String> = ["vulkan"]
    static let MEASURED_VULKAN_BACKENDS: Set<String> = ["vulkan"]
    //Level 4 logs how much memory each part took, which the app reads
    static let LOG_VERBOSITY = 4

    //Real cores, never the hyper-threaded count
    static func physicalCores() -> Int
    {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.physicalcpu", &value, &size, nil, 0) == 0, value > 0 { return Int(value) }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    //Never more than the real cores where the engine says so, as hyper-threads made it much slower
    static func threads(user: Int?, engine: Engine, capped: Bool, fast: Int = fastCores(), physical: Int = physicalCores()) -> Int?
    {
        let own = engine.defaultValue(of: "--threads").flatMap { Int($0) }
        var threads = user ?? (own == nil ? (engine.manifest.threads ?? fast) : nil)
        if capped, let wanted = threads ?? own, wanted > physical { threads = physical }
        return threads
    }

    static func fastCores() -> Int
    {
        for name in ["hw.perflevel0.physicalcpu", "hw.physicalcpu"]
        {
            var value: Int32 = 0
            var size = MemoryLayout<Int32>.size
            if sysctlbyname(name, &value, &size, nil, 0) == 0, value > 0 { return Int(value) }
        }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    //Reading experts from the SSD was fastest on 8 of the 10 cores of an M4
    static func diskThreads(fast: Int = fastCores(), physical: Int = physicalCores()) -> Int
    {
        max(fast, min(physical - 2, DISK_WRITERS))
    }

    //Reading a long message gains from every core
    static func diskReaders(fast: Int = fastCores(), physical: Int = physicalCores()) -> Int
    {
        max(fast, physical - 2)
    }

    static let DISK_WRITERS = 8 //More were no faster on an M5 Pro, and slower when other apps were busy
}

struct Engine: Equatable, Identifiable
{
    var manifest: EngineManifest
    var folder: URL

    var id: String { manifest.id }
    var backend: String { manifest.backend.lowercased() }
    var usesGraphicsCard: Bool { backend != "cpu" }

    var serverURL: URL
    {
        if manifest.server.hasPrefix("/") { return URL(fileURLWithPath: manifest.server) }
        return folder.appendingPathComponent(manifest.server)
    }

    var environment: [String: String]
    {
        var result: [String: String] = [:]
        for (key, value) in manifest.env ?? [:]
        {
            result[key] = EnginePaths.fill(value, engine: folder)
        }
        return result
    }

    var defaultArgs: [String]
    {
        (manifest.defaultArgs ?? []).map { EnginePaths.fill($0, engine: folder) }
    }

    var folderValues: [String]
    {
        [manifest.env.map { Array($0.values) }, manifest.defaultArgs, manifest.cpuOnlyArgs, manifest.moeArgs].flatMap { $0 ?? [] }.filter { $0.contains(EnginePaths.DATA_FOLDER) }
    }

    func defaultValue(of flag: String) -> String?
    {
        guard let group = EngineArguments.groups(defaultArgs).first(where: { EngineArguments.canonical($0[0]) == flag }) else { return nil }
        return group.count > 1 ? group[1] : ""
    }

    var locksFlashAttention: Bool
    {
        defaultValue(of: "--flash-attn") != nil || manifest.flashAttention?.lowercased() == "unsupported"
    }

    var flashAttentionDefault: Bool
    {
        if let fixed = defaultValue(of: "--flash-attn") { return fixed.lowercased() != "off" }
        switch manifest.flashAttention?.lowercased()
        {
        case "on": return true
        case "off", "unsupported": return false
        default: return !EngineTuning.FLASH_ATTENTION_OFF_BACKENDS.contains(backend) && usesGraphicsCard
        }
    }

    func flashAttention(choice: Bool?) -> Bool
    {
        locksFlashAttention ? flashAttentionDefault : (choice ?? flashAttentionDefault)
    }

    var cpuOnlyArgs: [String]
    {
        (manifest.cpuOnlyArgs ?? []).map { EnginePaths.fill($0, engine: folder) }
    }

    var moeArgs: [String]
    {
        (manifest.moeArgs ?? []).map { EnginePaths.fill($0, engine: folder) }
    }

    func budget(ramBytes: UInt64, cards: [GraphicsCard] = GraphicsCard.all, capabilities: EngineCapabilities = .unknown,
                pool: EnginePool = EnginePool()) -> MemoryBudget
    {
        var budget = memory(ramBytes: ramBytes, cards: cards)
        budget.tuning = tuning(capabilities: capabilities, pool: pool, ramBytes: ramBytes, cards: cards)
        budget.expertTuning = expertTuning(capabilities: capabilities, pool: pool, ramBytes: ramBytes, cards: cards)
        budget.pictures = pictureTuning
        budget.readsExperts = budget.unified && capabilities.flags.contains(EngineArguments.READ_EXPERTS)
        if budget.readsExperts, capabilities.flags.isSuperset(of: [EngineArguments.CHIP_READS, "--cpu-moe"]) { budget.chipReadsFrom = FitNumbers.CHIP_READS_FROM }
        return budget
    }

    var pictureTuning: PictureTuning
    {
        var tuning = PictureTuning()
        guard let own = manifest.pictures?.value else { return tuning }
        if let tokens = own.fullTokens, tokens > 0 { tuning.fullTokens = min(tokens, 1 << 16) }
        if let tokens = own.normalTokens, tokens > 0 { tuning.normalTokens = tokens }
        tuning.normalTokens = min(tuning.normalTokens, tuning.fullTokens)
        tuning.reservedTokens = own.reservedTokens.flatMap { $0 > 0 ? min($0, 1 << 16) : nil }
        tuning.onCard = own.onCard ?? true
        tuning.workingBytes = own.workingMB.flatMap { $0 > 0 ? UInt64($0) * MemoryBudget.MEGABYTE : nil }
        return tuning
    }

    var tuning: [String: ArchitectureTuning] { tuning(capabilities: .unknown) }

    //Leaves out any layering this app or this engine build cannot use
    private func layouts(_ entry: EngineManifest.Architecture, capabilities: EngineCapabilities, pool: EnginePool,
                         ramBytes: UInt64, cards: [GraphicsCard]) -> (offered: [LayoutTuning], withheld: [WithheldLayout])
    {
        var result: [LayoutTuning] = []
        var withheld: [WithheldLayout] = []
        for item in entry.layouts?.value ?? []
        {
            guard let layout = item.value, let id = layout.id, !id.isEmpty, var args = layout.args, !args.isEmpty,
                  let strategy = LayeringStrategy(named: layout.strategy),
                  !result.contains(where: { $0.id == id }), !withheld.contains(where: { $0.id == id }) else { continue }
            let name = layout.name.flatMap { $0.isEmpty ? nil : $0 } ?? id
            let written = args + (layout.env ?? [:]).values.sorted()
            if written.contains(where: { EnginePaths.isRefused($0) })
            {
                withheld.append(WithheldLayout(id: id, reason: "\(name) names a folder outside the app's data folder"))
                continue
            }
            var companion: EngineCompanion?
            if let named = layout.engine
            {
                guard let other = named.value, !other.isEmpty else
                {
                    withheld.append(WithheldLayout(id: id, reason: "\(name) does not say properly which engine it needs"))
                    continue
                }
                if other != self.id
                {
                    switch pool.companion(other, for: name, options: args.filter { EngineArguments.isFlag($0) }, ramBytes: ramBytes, cards: cards)
                    {
                    case .ready(let found): companion = found
                    case .unusable(let reason):
                        withheld.append(WithheldLayout(id: id, reason: reason))
                        continue
                    }
                }
            }
            let home = (companion?.engine ?? self).folder
            args = args.map { EnginePaths.fill($0, engine: home) }
            let filled = args.map { $0.replacingOccurrences(of: LayoutTuning.TIER_PLACEHOLDER, with: "") }
            if filled.contains(where: { $0.contains("${") }) { continue }
            if strategy != .tiered, filled != args { continue }
            if companion == nil, args.contains(where: { EngineArguments.isFlag($0) && !capabilities.supports($0) }) { continue }
            var tuning = LayoutTuning(id: id, name: name, strategy: strategy, args: args)
            tuning.companion = companion
            tuning.summary = layout.summary ?? ""
            for (key, value) in layout.env ?? [:] { tuning.environment[key] = EnginePaths.fill(value, engine: home) }
            tuning.folderValues = written.filter { $0.contains(EnginePaths.DATA_FOLDER) }
            tuning.tierBytes = layout.cardMemoryMB.flatMap { $0 > 0 ? UInt64($0) * MemoryBudget.MEGABYTE : nil }
            tuning.tierLimitBytes = layout.cardBudgetMB.flatMap { $0 > 0 ? UInt64($0) * MemoryBudget.MEGABYTE : nil }
            tuning.requiresMetadata = layout.requiresMetadata ?? ""
            tuning.measured = layout.measured ?? ""
            tuning.experimental = layout.experimental ?? false
            //Only a tier shares the card with the working buffer
            tuning.choosesReadingStep = strategy == .tiered && (companion?.capabilities ?? capabilities).supports(EngineArguments.READING_STEP)
                                        && !args.contains { EngineArguments.canonical($0) == EngineArguments.READING_STEP }
            result.append(tuning)
        }
        return (result, withheld)
    }

    func tuning(capabilities: EngineCapabilities, pool: EnginePool = EnginePool(), ramBytes: UInt64 = 0, cards: [GraphicsCard] = []) -> [String: ArchitectureTuning]
    {
        var result: [String: ArchitectureTuning] = [:]
        for (name, entry) in manifest.architectures?.value ?? [:]
        {
            guard let measured = entry.value else { continue }
            var tuning = ArchitectureTuning()
            tuning.preferProcessor = measured.preferredLayout?.lowercased() == "cpuonly"
            tuning.cacheBytesPerToken = measured.kvBytesPerContextToken.flatMap { $0 > 0 ? UInt64($0) : nil }
            tuning.cacheFixedBytes = UInt64(max(measured.contextFixedMB ?? 0, 0)) * MemoryBudget.MEGABYTE
            for (context, megabytes) in measured.computeMBByContext ?? [:]
            {
                if let context = Int(context), context > 0, megabytes > 0 { tuning.workingBytesByContext[context] = UInt64(megabytes) * MemoryBudget.MEGABYTE }
            }
            for (step, points) in measured.computeMBByStep ?? [:]
            {
                guard let step = Int(step), step > 0 else { continue }
                for (context, megabytes) in points
                {
                    if let context = Int(context), context > 0, megabytes > 0 { tuning.workingBytesByStep[step, default: [:]][context] = UInt64(megabytes) * MemoryBudget.MEGABYTE }
                }
            }
            tuning.maxContextExpertsInMemory = measured.maxContextExpertsInMemory.flatMap { $0 > 0 ? $0 : nil }
            tuning.draftCardBytes = UInt64(max(measured.draft?.cardMemoryMB ?? 0, 0)) * MemoryBudget.MEGABYTE
            tuning.source = measured.measuredOn ?? ""
            tuning.listsLayouts = measured.layouts != nil
            (tuning.layouts, tuning.withheld) = layouts(measured, capabilities: capabilities, pool: pool, ramBytes: ramBytes, cards: cards)
            //Automatic is what a failure falls back to, so it is never an experimental one on another engine
            if let usual = measured.defaultLayout?.value, let layout = tuning.layouts.first(where: { $0.id == usual }),
               layout.companion == nil || !layout.experimental { tuning.defaultLayout = usual }
            result[name] = tuning
        }
        return result
    }

    private func expertTuning(capabilities: EngineCapabilities, pool: EnginePool, ramBytes: UInt64, cards: [GraphicsCard]) -> ArchitectureTuning?
    {
        guard let entry = manifest.expertModels?.value else { return nil }
        var tuning = ArchitectureTuning()
        tuning.preferProcessor = entry.preferredLayout?.lowercased() == "cpuonly"
        (tuning.layouts, tuning.withheld) = layouts(entry, capabilities: capabilities, pool: pool, ramBytes: ramBytes, cards: cards)
        for index in tuning.layouts.indices
        {
            tuning.layouts[index].support = (tuning.layouts[index].companion?.engine ?? self).expertSupport
        }
        return tuning
    }

    func draft(for info: GGUFInfo) -> EngineManifest.Draft?
    {
        guard let draft = manifest.architectures?.value?[info.architecture]?.value?.draft,
              let type = draft.type, !type.isEmpty, let args = draft.args, !args.isEmpty,
              let key = draft.requiresMetadata, !key.isEmpty, info.count(ofKey: key) >= 1, info.hasDraftBlock else { return nil }
        return draft
    }

    func capsThreads(for info: GGUFInfo?) -> Bool
    {
        info?.isMixtureOfExperts == true && manifest.moe?.value?.maxThreads?.lowercased().contains("physical") == true
    }

    private func memory(ramBytes: UInt64, cards: [GraphicsCard]) -> MemoryBudget
    {
        if !usesGraphicsCard { return .processorOnly(ramBytes: ramBytes) }
        let declared = manifest.gpu?.vramMB.flatMap { $0 > 0 ? $0 : nil }
        let card = GraphicsCard.separate(among: cards)
        let found = card.map { Int($0.memoryBytes / MemoryBudget.MEGABYTE) }
        var budget: MemoryBudget
        //Intel's built-in graphics are slower than the processor, so such a Mac has no card to speak of
        if manifest.arch == "x86_64", found == nil, !cards.isEmpty { budget = .processorOnly(ramBytes: ramBytes) }
        else if let size = found ?? declared
        {
            //What the engine keeps free on its own card is kept free on any other
            let reserve = manifest.gpu?.safeBudgetMB.flatMap { safe in safe > 0 ? declared.map { max($0 - safe, 0) } : nil } ?? manifest.gpu?.reserveMB
            budget = .discrete(vramMB: size, ramBytes: ramBytes, reserveMB: reserve, name: card?.name ?? manifest.gpu?.name ?? "")
        }
        else if let chip = GraphicsCard.shared(among: cards)
        {
            budget = .unifiedMemory(ramBytes: ramBytes, workingSetBytes: chip.memoryBytes, name: chip.name)
        }
        else
        {
            budget = backend == "metal" ? .unifiedMemory(ramBytes: ramBytes) : .processorOnly(ramBytes: ramBytes)
        }
        if EngineTuning.MEASURED_VULKAN_BACKENDS.contains(backend) { budget.workingRule = .measuredVulkan }
        return budget
    }
}

enum EngineCatalogue
{
    static var currentArch: String
    {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static func searchFolders() -> [URL]
    {
        var folders = [AppInfo.enginesFolder]
        if let extra = ProcessInfo.processInfo.environment["LOCALISE_ENGINES"], !extra.isEmpty
        {
            folders.append(URL(fileURLWithPath: extra, isDirectory: true))
        }
        if let resources = Bundle.main.resourceURL
        {
            folders.append(resources.appendingPathComponent("Engines", isDirectory: true))
        }
        return folders
    }

    static func discover(in folders: [URL]) -> [Engine]
    {
        var engines: [Engine] = []
        var seen = Set<String>()
        for folder in folders
        {
            let children = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            {
                let file = child.appendingPathComponent("engine.json")
                guard let data = try? Data(contentsOf: file),
                      let manifest = try? JSONDecoder().decode(EngineManifest.self, from: data),
                      !seen.contains(manifest.id)
                else { continue }
                seen.insert(manifest.id)
                engines.append(Engine(manifest: manifest, folder: child))
            }
        }
        return engines
    }

    static func usable(_ engines: [Engine], arch: String = currentArch) -> [Engine]
    {
        engines.filter
        {
            $0.manifest.arch == arch && FileManager.default.isExecutableFile(atPath: $0.serverURL.path)
        }
    }

    static func selectable(_ engines: [Engine], arch: String = currentArch) -> [Engine]
    {
        usable(engines, arch: arch).filter { $0.manifest.onlyForLayouts?.value != true }
    }

    static func helpers(among engines: [Engine], arch: String = currentArch) -> Set<String>
    {
        let here = engines.filter { $0.manifest.arch == arch }
        let declared = Set(here.filter { $0.manifest.onlyForLayouts?.value == true }.map(\.id))
        let mains = here.filter { !declared.contains($0.id) }
        let named = mains.reduce(into: Set<String>()) { $0.formUnion($1.companionIDs) }
        return mains.allSatisfy { named.contains($0.id) } ? declared : declared.union(named)
    }

    //A helper is never chosen by itself, even when nothing else is there
    static func choose(from engines: [Engine], preferredID: String? = nil, arch: String = currentArch) -> Engine?
    {
        let allowed = selectable(engines, arch: arch)
        if let preferredID, let match = allowed.first(where: { $0.id == preferredID }) { return match }
        let helpers = helpers(among: engines, arch: arch)
        let candidates = allowed.filter { !helpers.contains($0.id) }
        return candidates.first { $0.manifest.backend.lowercased() != "cpu" } ?? candidates.first
    }

    static func whyNone(among engines: [Engine], arch: String = currentArch) -> String
    {
        let forThisMac = engines.filter { $0.manifest.arch == arch }
        let helpers = helpers(among: engines, arch: arch)
        if let helper = forThisMac.first, forThisMac.allSatisfy({ helpers.contains($0.id) })
        {
            return "The engine \"\(helper.id)\" only runs one layering for another engine, and no main engine for this Mac was found."
        }
        if let broken = forThisMac.first(where: { !helpers.contains($0.id) })
        {
            return "The engine \"\(broken.id)\" is listed but its program is missing or cannot be run: \(broken.serverURL.path)"
        }
        if !engines.isEmpty
        {
            let found = engines.map { "\($0.id) (\($0.manifest.arch))" }.joined(separator: ", ")
            return "No engine for this Mac's processor (\(arch)) was found. The ones found are for another kind of Mac: \(found)."
        }
        return "No engine for this Mac's processor (\(arch)) was found. Put an engine folder with an engine.json in \(AppInfo.enginesFolder.path)."
    }
}

//Read from --help, so a flag this build does not know is never passed
struct EngineCapabilities: Equatable
{
    var flags: Set<String> = []
    var flashAttentionTakesValue = true
    var specTypes: Set<String> = []
    var failure: String?

    static let unknown = EngineCapabilities()

    func supports(_ flag: String) -> Bool
    {
        flags.isEmpty || flags.contains(flag)
    }

    var supportsExpertPlacement: Bool { supports("--cpu-moe") || supports("--n-cpu-moe") }

    //Nothing known means no
    func supportsDraft(_ type: String) -> Bool
    {
        flags.contains("--spec-type") && specTypes.contains(type)
    }

    static func parse(help: String) -> EngineCapabilities
    {
        var result = EngineCapabilities()
        for line in help.split(separator: "\n") where line.hasPrefix("-")
        {
            let words = line.split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
            var spellings: [String] = []
            for word in words
            {
                guard word.hasPrefix("-"), word.count > 1, Double(word) == nil else { break }
                spellings.append(word)
            }
            result.flags.formUnion(spellings)
            if spellings.contains("--flash-attn") { result.flashAttentionTakesValue = line.contains("[") }
            if spellings.contains("--spec-type"), let flag = line.range(of: "--spec-type")
            {
                var kinds = line[flag.upperBound...].drop { $0 == " " }
                if let gap = kinds.range(of: "  ") { kinds = kinds[..<gap.lowerBound] }
                for kind in kinds.split(whereSeparator: { ",|[]{}() ".contains($0) })
                {
                    result.specTypes.insert(String(kind))
                }
            }
        }
        return result
    }
}

//Anything not passed here stays at llama.cpp's own default
enum EngineArguments
{
    struct Options: Equatable
    {
        var modelPath: String
        var host = "127.0.0.1"
        var port: Int
        var contextLength: Int
        var gpuLayers: Int
        var flashAttention: Bool?
        var apiKey: String? //Goes in the environment, as other users can read the command line
        var threads: Int?
        var readingThreads: Int?
        var cpuExpertLayers = 0
        var blockCount = 0
        var loadDetail = true
        var modelName: String?
        var draftType: String?
        var draftArgs: [String] = []
        var layoutArgs: [String]?
        var environment: [String: String] = [:]
        var folderValues: [String] = []
        var pictures: PicturePlan?
        var keptBytes: UInt64 = 0 //Experts to hold in memory, reading the others from the SSD
        var readingStep: Int?
        var chipReadsFrom = 0 //The least tokens in a batch that the graphics chip reads in the SSD mode, 0 for none
        var avoidsGraphics = false //Not even for reading prompts
        var staysInFile = false //Not copied out of the file, so that macOS can drop its pages
        var promptCacheBytes: UInt64? //Room for chats that are not open, nil for the engine's own choice
        var savedPoints: Int?
    }

    static let READING_STEP = "--ubatch-size"
    static let PROMPT_CACHE = "--cache-ram"
    static let SAVED_POINTS = "--ctx-checkpoints"
    static let READ_EXPERTS = "--moe-disk-mib"
    static let CHIP_READS = "--moe-disk-gpu-from"

    static func follow(_ estimate: LoadEstimate, options: inout Options)
    {
        (options.promptCacheBytes, options.savedPoints) = (estimate.spareBytes, estimate.savedPoints)
        options.avoidsGraphics = estimate.avoidsGraphics
        options.staysInFile = estimate.verdict == .tooBig && estimate.strategy.nothingOnCard || estimate.strategy == .mostlyOnChip
        if estimate.strategy == .fromDisk { (options.keptBytes, options.readingStep, options.chipReadsFrom) = (estimate.keptBytes, estimate.readingStep, estimate.chipReadsFrom) }
        guard let layout = estimate.layering else { return }
        options.layoutArgs = layout.arguments(tierBytes: estimate.tierBytes)
        if let step = estimate.readingStep { options.layoutArgs? += [READING_STEP, String(step)] }
        options.environment = layout.environment
        options.folderValues = layout.folderValues
    }

    //Two words ahead and only when the model is sure, as a wrong one costs reads from the SSD
    static let DISK_DRAFT = ["--spec-type", "draft-mtp", "--spec-draft-n-vocab", "100000", "--spec-draft-n-max", "2", "--spec-draft-p-min", "0.8"]

    //Kinds the engine can draft with. Asked for on another kind, it does not start
    static let DRAFTERS: Set<String> = ["qwen3next", "qwen35moe", "qwen4exp", "deepseek2", "mistral4", "deepseek32", "glm-dsa", "glm4moe", "glm5-next", "deepseek4", "step35",
                                        "bailingmoe3", "nemotron_h_moe", "hy_v3", "mimo2", "mellum", "cohere2moe", "xing4_0"]

    static let DRAFTERS_OF_MORE: Set<String> = ["hy_v3", "mimo2", "step35"] //The others can only use one drafting layer

    static func draftFromDisk(_ info: GGUFInfo, options: inout Options)
    {
        guard options.keptBytes > 0, info.hasDraftBlock, DRAFTERS.contains(info.architecture),
              info.nextnPredictLayers == 1 || info.nextnPredictLayers > 1 && DRAFTERS_OF_MORE.contains(info.architecture) else { return }
        (options.draftType, options.draftArgs) = ("draft-mtp", DISK_DRAFT)
    }

    static func isFlag(_ word: String) -> Bool
    {
        word.hasPrefix("-") && Double(word) == nil
    }

    private static let aliases: [String: String] = [
        "-m": "--model", "-c": "--ctx-size", "-ngl": "--n-gpu-layers", "--gpu-layers": "--n-gpu-layers",
        "-fa": "--flash-attn", "-np": "--parallel", "--webui": "--no-webui", "--no-ui": "--no-webui", "--ui": "--no-webui",
        "-ub": "--ubatch-size", "-mm": "--mmproj", "-t": "--threads", "-cmoe": "--cpu-moe", "-ncmoe": "--n-cpu-moe", "-a": "--alias",
        "-lv": "--verbosity", "--log-verbosity": "--verbosity", "-v": "--verbosity", "--verbose": "--verbosity", "--log-verbose": "--verbosity"
    ]

    //The app always sets these, so an engine's own copy is dropped
    private static let appOwned: Set<String> = ["--model", "--host", "--port", "--ctx-size", "--n-gpu-layers", "--no-webui", "--api-key", "--api-key-file"]

    static func canonical(_ flag: String) -> String
    {
        aliases[flag] ?? flag
    }

    static func groups(_ args: [String]) -> [[String]]
    {
        var result: [[String]] = []
        for arg in args
        {
            let isFlag = arg.hasPrefix("-") && Double(arg) == nil
            if isFlag || result.isEmpty { result.append([arg]) }
            else { result[result.count - 1].append(arg) }
        }
        return result
    }

    static func build(engine: Engine, options: Options, capabilities: EngineCapabilities = .unknown) -> [String]
    {
        var extras = groups(engine.defaultArgs).filter { !appOwned.contains(canonical($0[0])) }
        //A layering's arguments win over the engine's defaults
        let layering = Set((options.layoutArgs ?? []).filter { isFlag($0) }.map { canonical($0) })
        extras.removeAll { layering.contains(canonical($0[0])) }
        func engineSets(_ flag: String) -> Bool { layering.contains(flag) || extras.contains { canonical($0[0]) == flag } }

        let chipReads = options.keptBytes > 0 && options.chipReadsFrom > 0 && capabilities.flags.isSuperset(of: [CHIP_READS, "--cpu-moe"])

        var args = ["--model", options.modelPath,
                    "--host", options.host,
                    "--port", String(options.port),
                    "--ctx-size", String(options.contextLength)]
        if let layout = options.layoutArgs { args += layout }
        else if chipReads { args += ["--n-gpu-layers", "99", "--cpu-moe", CHIP_READS, String(options.chipReadsFrom)] }
        //Some engines need more than a zero to really keep off the card
        else if options.gpuLayers <= 0, !engine.cpuOnlyArgs.isEmpty { args += engine.cpuOnlyArgs }
        else
        {
            args += ["--n-gpu-layers", String(max(options.gpuLayers, 0))]
            if options.avoidsGraphics, capabilities.supports("--device") { args += ["--device", "none"] }
        }

        if options.layoutArgs == nil, options.cpuExpertLayers > 0, options.gpuLayers > 0, !engineSets("--cpu-moe"), !engineSets("--n-cpu-moe")
        {
            let all = options.blockCount > 0 && options.cpuExpertLayers >= options.blockCount
            if all, !engine.moeArgs.isEmpty { args += engine.moeArgs }
            else if !all, capabilities.supports("--n-cpu-moe") { args += ["--n-cpu-moe", String(options.cpuExpertLayers)] }
            else if capabilities.supports("--cpu-moe") { args += ["--cpu-moe"] } //Keeping more off the card is the safe direction
        }

        if options.keptBytes > 0
        {
            args += [READ_EXPERTS, String(options.keptBytes / MemoryBudget.MEGABYTE)]
            //Repacking would copy the other weights into memory that macOS may have to write to the SSD
            if capabilities.supports("--no-repack") { args += ["--no-repack"] }
            if let step = options.readingStep, !engineSets(READING_STEP) { args += [READING_STEP, String(step)] }
        }
        else if options.staysInFile, capabilities.supports("--no-repack"), !engineSets("--no-repack") { args += ["--no-repack"] }

        if let room = options.promptCacheBytes, capabilities.flags.contains(PROMPT_CACHE), !engineSets(PROMPT_CACHE)
        {
            args += [PROMPT_CACHE, String(room / MemoryBudget.MEGABYTE)]
        }
        if let points = options.savedPoints, points < FitNumbers.POINTS_MOST, capabilities.flags.contains(SAVED_POINTS), !engineSets(SAVED_POINTS)
        {
            args += [SAVED_POINTS, String(points)]
        }

        if let type = options.draftType, !options.draftArgs.isEmpty, capabilities.supportsDraft(type), !engineSets("--spec-type")
        {
            args += options.draftArgs
        }

        //The engine puts the picture reader on the card unless told not to
        if let pictures = options.pictures, capabilities.supports("--mmproj"), !engineSets("--mmproj")
        {
            args += ["--mmproj", pictures.path]
            if !pictures.onCard, capabilities.supports("--no-mmproj-offload") { args += ["--no-mmproj-offload"] }
            if capabilities.supports("--image-max-tokens"), !engineSets("--image-max-tokens") { args += ["--image-max-tokens", String(pictures.maxTokens)] }
        }

        if let threads = options.threads, threads > 0, !layering.contains("--threads")
        {
            extras.removeAll { canonical($0[0]) == "--threads" }
            args += ["--threads", String(threads)]
            if let reading = options.readingThreads, reading > threads, capabilities.supports("--threads-batch"), !engineSets("--threads-batch") { args += ["--threads-batch", String(reading)] }
        }

        if capabilities.supports("--no-webui") { args += ["--no-webui"] }
        //A comma would split the name into several
        if let name = options.modelName?.replacingOccurrences(of: ",", with: " "), !name.isEmpty,
           capabilities.supports("--alias"), !engineSets("--alias")
        {
            args += ["--alias", name]
        }
        //Tool calling needs the model's own chat template
        if capabilities.supports("--jinja"), !engineSets("--jinja"), !engineSets("--no-jinja") { args += ["--jinja"] }
        //A full context must be an error, not drop the start of the chat without saying
        if capabilities.supports("--no-context-shift"), !engineSets("--context-shift"), !engineSets("--no-context-shift")
        {
            args += ["--no-context-shift"]
        }

        if !engineSets("--flash-attn"), let on = options.flashAttention
        {
            if capabilities.flashAttentionTakesValue { args += ["--flash-attn", on ? "on" : "off"] }
            else if on { args += ["--flash-attn"] }
        }

        //One slot, so the whole context belongs to one chat
        if !engineSets("--parallel") { args += ["--parallel", "1"] }
        if options.loadDetail, !engineSets("--verbosity"), capabilities.supports("-lv")
        {
            args += ["-lv", String(EngineTuning.LOG_VERBOSITY)]
        }
        for group in extras { args += group }
        return args
    }

    //nil leaves it on llama.cpp's "auto"
    static func flashAttentionArgument(engine: Engine, choice: Bool?) -> Bool?
    {
        if engine.locksFlashAttention
        {
            return engine.defaultValue(of: "--flash-attn") == nil ? false : nil
        }
        if let choice { return choice }
        switch engine.manifest.flashAttention?.lowercased()
        {
        case "on": return true
        case "off": return false
        default: return EngineTuning.FLASH_ATTENTION_OFF_BACKENDS.contains(engine.backend) ? false : nil
        }
    }

    static func commandLine(engine: Engine, arguments: [String]) -> String
    {
        ([engine.serverURL.path] + arguments).map
        { word in
            word.contains(where: { " \"'$&|;<>()*?".contains($0) }) ? "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'" : word
        }
        .joined(separator: " ")
    }
}

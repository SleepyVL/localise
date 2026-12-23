import Foundation

//Layerings for expert models that engine.json does not measure by name

struct ExpertSupport: Equatable
{
    enum Standing: Equatable
    {
        case proven
        case untested
    }

    var proven: Set<String> = []
    var experimental: Set<String> = []

    func standing(of architecture: String) -> Standing?
    {
        if architecture.isEmpty { return nil }
        if proven.contains(architecture) { return .proven }
        return experimental.contains(architecture) ? .untested : nil
    }
}

extension Engine
{
    var expertSupport: ExpertSupport
    {
        let said = manifest.expertArchitectures?.value
        return ExpertSupport(proven: Set(said?.proven?.value ?? []), experimental: Set(said?.experimental?.value ?? []))
    }
}

extension MemoryBudget
{
    func tuning(for info: GGUFInfo) -> ArchitectureTuning?
    {
        let own = tuning[info.architecture]
        guard info.isMixtureOfExperts, own?.listsLayouts != true, let general = expertTuning else { return own }
        var result = own ?? ArchitectureTuning()
        result.withheld = general.withheld
        for layout in general.layouts
        {
            guard let standing = layout.support?.standing(of: info.architecture) else
            {
                result.withheld.append(WithheldLayout(id: layout.id, reason: "\(layout.name) has not been tried with this kind of model (\(info.architecture))"))
                continue
            }
            if layout.strategy != .processor, let problem = ExpertEstimate.problem(info)
            {
                result.withheld.append(WithheldLayout(id: layout.id, reason: "the graphics memory \(layout.name) needs cannot be worked out: \(problem)"))
                continue
            }
            var offered = layout
            offered.untested = standing == .untested
            if offered.untested { offered.experimental = true }
            result.layouts.append(offered)
        }
        return result
    }
}

//Every figure must come out too high, as filling the card slows the whole Mac down
enum ExpertEstimate
{
    static let RECURRENT_COPIES = 4.0 //The state itself and one for each token that may be drafted
    static let WORKING_BASE_MB = 256.0 //For every 2,048 numbers a token is held in
    static let WORKING_WIDTH = 2048.0
    static let WORKING_SPARE = 1.25
    static let DRAFT_BATCH = 2048.0
    static let DRAFT_STREAMS = 4.0
    static let DRAFT_SPARE_MB = 128.0
    private static let LARGEST = Double(UInt64(1) << 50) //Stops a damaged header asking for more than this

    private static func most(_ info: GGUFInfo, _ key: String) -> Double
    {
        let name = info.architecture + "." + key
        if let list = info.metadata[name]?.numbers { return Double(max(list.max() ?? 0, 0)) }
        return Double(info.count(ofKey: name))
    }

    private static func heads(_ info: GGUFInfo) -> Double { max(Double(info.headCount), most(info, "attention.head_count")) }

    private static func headLength(_ info: GGUFInfo) -> Double
    {
        func longest(_ name: String, _ known: Int) -> Double { max(Double(known), most(info, "attention." + name), most(info, "attention.\(name)_swa")) }
        let key = max(longest("key_length", info.keyLength), heads(info) > 0 ? Double(info.embeddingLength) / heads(info) : 0)
        let value = longest("value_length", info.valueLength)
        return key + (value > 0 ? value : key)
    }

    static func problem(_ info: GGUFInfo) -> String?
    {
        guard let layout = info.layout, layout.totalBytes > 0, layout.blockBytes.count >= info.blockCount else { return "the file's list of weights could not be read" }
        if layout.totalExpertBytes == 0 { return "the file lists no expert weights" }
        if info.blockCount == 0 || info.embeddingLength == 0 || heads(info) == 0 { return "the file does not say how big its layers are" }
        return nil
    }

    static func attentionLayers(_ info: GGUFInfo) -> Double
    {
        let blocks = info.blockCount
        if let recurrent = info.metadata[info.architecture + ".attention.recurrent_layers"]?.numbers
        {
            return Double(blocks - recurrent.prefix(blocks).filter { $0 != 0 }.count)
        }
        if let heads = info.metadata[info.architecture + ".attention.head_count_kv"]?.numbers
        {
            return Double(blocks - heads.prefix(blocks).filter { $0 == 0 }.count)
        }
        let every = info.count(ofKey: info.architecture + ".full_attention_interval")
        let trunk = max(blocks - info.nextnPredictLayers, 0)
        return every > 1 ? Double(blocks - trunk + trunk / every) : Double(blocks)
    }

    static func cacheBytesPerToken(_ info: GGUFInfo) -> UInt64
    {
        let shared = most(info, "attention.head_count_kv")
        let keys = (shared > 0 ? shared : heads(info)) * headLength(info) * Double(FitNumbers.CACHE_BYTES_PER_NUMBER)
        //Up to three rows for each token: a key, a gate and a pooled key
        let index = most(info, "attention.indexer.key_length") * 3 * Double(FitNumbers.CACHE_BYTES_PER_NUMBER)
        return whole((keys + index) * attentionLayers(info), limit: Double(1 << 30))
    }

    //Same sums as llama.cpp's n_embd_r and n_embd_s, in 32-bit numbers
    static func recurrentBytes(_ info: GGUFInfo) -> UInt64
    {
        let width = Double(info.embeddingLength)
        let kernel = most(info, "ssm.conv_kernel")
        let inner = most(info, "ssm.inner_size")
        let state = most(info, "ssm.state_size")
        var numbers = max(kernel - 1, 0) * (inner + 2 * most(info, "ssm.group_count") * state) + state * inner
        numbers += width * max(most(info, "shortconv.l_cache") - 1, 0)
        let wkv = most(info, "wkv.head_size")
        if wkv > 0 { numbers += width * (wkv + most(info, "token_shift_count")) }
        let kda = most(info, "kda.head_dim")
        numbers += heads(info) * kda * (3 * max(kernel - 1, 3) + kda)
        //The file does not say, so assume one square for each head
        if numbers == 0, attentionLayers(info) < Double(info.blockCount) { numbers = heads(info) * headLength(info) * headLength(info) }
        let without = Double(info.blockCount) - attentionLayers(info)
        return whole(numbers * 4 * RECURRENT_COPIES * (without > 0 ? without : Double(info.blockCount)))
    }

    static func workingBytes(_ info: GGUFInfo, contextLength: Int, flashAttention: Bool, step: Int = Int(FitNumbers.BATCH_SLOTS)) -> UInt64
    {
        let base = WORKING_BASE_MB * Double(FitNumbers.MEGABYTE) * max(1, (Double(info.embeddingLength) / WORKING_WIDTH).rounded(.up))
        let cell = flashAttention ? Double(FitNumbers.CELL_BYTES_FLASH) : Double(FitNumbers.CELL_BYTES_PER_HEAD) * heads(info) + Double(FitNumbers.CELL_BYTES_EXTRA)
        return whole(base + Double(max(contextLength, 0)) * Double(step) * cell * WORKING_SPARE)
    }

    //The drafting block's cache is already counted with the layers
    static func draftBytes(_ info: GGUFInfo) -> UInt64
    {
        whole(DRAFT_BATCH * Double(info.embeddingLength) * DRAFT_STREAMS * 4 + DRAFT_SPARE_MB * Double(FitNumbers.MEGABYTE))
    }

    //Weights of an unknown type are counted on the card, as they may be there
    static func cautious(_ info: GGUFInfo) -> GGUFInfo
    {
        guard var layout = info.layout else { return info }
        var result = info
        let unknown = info.weightBytes - layout.totalBytes
        layout.outputBytes += unknown
        result.layout = layout
        return result
    }

    static func complete(_ known: ArchitectureTuning?, info: GGUFInfo, contextLength: Int, flashAttention: Bool,
                         step: Int = Int(FitNumbers.BATCH_SLOTS)) -> ArchitectureTuning
    {
        var result = known ?? ArchitectureTuning()
        if result.cacheBytesPerToken == nil { result.cacheBytesPerToken = cacheBytesPerToken(info) }
        if result.cacheFixedBytes == 0 { result.cacheFixedBytes = recurrentBytes(info) }
        if result.workingBytesByContext.isEmpty
        {
            result.workingBytesByContext = [max(contextLength, 1): workingBytes(info, contextLength: contextLength, flashAttention: flashAttention, step: step)]
        }
        if result.draftCardBytes == 0 { result.draftCardBytes = draftBytes(info) }
        return result
    }

    private static func whole(_ bytes: Double, limit: Double = LARGEST) -> UInt64
    {
        UInt64(min(max(bytes, 0), limit).rounded(.up))
    }
}

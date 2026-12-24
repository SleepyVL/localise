import Foundation

//The memory a chat takes in each layer, from what the file says about itself
//Layers can remember everything, only the last words, or a state of one size
enum CacheShape
{
    static let CELLS_AT_ONCE = 256 //The engine rounds a short memory up to this
    //Kinds whose header leaves out that only every so many layers remember everything
    static let WHOLE_EVERY = ["gpt-oss": 2, "gemma2": 2, "gemma3": 6, "gemma3n": 5, "olmo2": 4, "cohere2": 4, "exaone4": 4]
    private static let LARGEST = Double(UInt64(1) << 40) //For each layer. Stops a damaged header asking for more

    //countingAll: a layer that only the header's finer keys call light counts like the others
    static func layers(_ info: GGUFInfo, contextLength: Int, step: Int = Int(FitNumbers.BATCH_SLOTS), drafting: Bool = false, countingAll: Bool = false) -> [UInt64]
    {
        shape(info, contextLength: contextLength, step: step, drafting: drafting, countingAll: countingAll).layers
    }

    //One saved point of the open chat. The engine makes them for memory that it cannot step back in: short windows and states
    static func point(_ info: GGUFInfo, contextLength: Int) -> UInt64
    {
        shape(info, contextLength: contextLength, step: 0, drafting: false, countingAll: false).short + ExpertEstimate.recurrentBytes(info) / UInt64(ExpertEstimate.RECURRENT_COPIES)
    }

    private static func shape(_ info: GGUFInfo, contextLength: Int, step: Int, drafting: Bool, countingAll: Bool) -> (layers: [UInt64], short: UInt64)
    {
        let blocks = max(info.blockCount, 1)
        let context = Double(max(contextLength, 0))
        let usual = Double(FitCalculator.cacheBytesPerLayerToken(info))
        func list(_ key: String) -> [Int]? { info.metadata[info.architecture + "." + key]?.numbers }
        func number(_ key: String) -> Int { min(info.count(ofKey: info.architecture + "." + key), 1 << 30) }
        let heads = list("attention.head_count_kv")
        let most = heads?.max() ?? 0
        if heads != nil, most == 0 { return (Array(repeating: ExpertEstimate.recurrentBytes(info) / UInt64(blocks), count: blocks), 0) }

        let window = number("attention.sliding_window")
        let every = max(number("attention.sliding_window_pattern"), WHOLE_EVERY[info.architecture] ?? 0)
        let windowed = window > 0 ? list("attention.sliding_window_pattern") ?? (every > 1 ? (0..<blocks).map { $0 % every < every - 1 ? 1 : 0 } : nil) : nil
        let shortCells = min(context, Double((window + step + CELLS_AT_ONCE - 1) / CELLS_AT_ONCE * CELLS_AT_ONCE))
        let shortLength = number("attention.key_length_swa") + number("attention.value_length_swa")
        let longLength = info.keyLength + info.valueLength
        let recurrent = countingAll ? nil : list("attention.recurrent_layers")
        let interval = countingAll || recurrent != nil ? 0 : number("full_attention_interval")
        let trunk = max(blocks - info.nextnPredictLayers, 0)
        let borrowed = min(number("attention.shared_kv_layers"), trunk) //These use the memory of an earlier layer
        let index = countingAll ? 0 : Double(number("attention.indexer.key_length")) * 3 * Double(FitNumbers.CACHE_BYTES_PER_NUMBER)

        var result: [UInt64] = []
        var light: [Int] = []
        var shortBytes: UInt64 = 0
        for block in 0..<blocks
        {
            let own = heads.map { block < $0.count ? $0[block] : most }
            let isLight = own == 0 || recurrent.map { block < $0.count && $0[block] != 0 } == true || (interval > 1 && block < trunk && block % interval != interval - 1)
            if isLight { light.append(block) }
            if isLight || (block < trunk && block >= trunk - borrowed) { result.append(0); continue }
            var each = own.map { usual / Double(max(most, 1)) * Double(max($0, 0)) } ?? usual
            let short = windowed.map { block < $0.count && $0[block] != 0 } == true
            if short, shortLength > 0, longLength > 0 { each = each / Double(longLength) * Double(shortLength) }
            result.append(UInt64(min((each + index) * (short ? shortCells : context), LARGEST).rounded(.up)))
            if short { shortBytes += UInt64(min((each + index) * min(context, Double(window)), LARGEST).rounded(.up)) }
        }

        let fine = info.metadata[info.architecture + ".attention.recurrent_layers"] != nil || number("full_attention_interval") > 1
        if countingAll, fine, light.isEmpty { return (result, shortBytes) }
        let state = ExpertEstimate.recurrentBytes(info) / (drafting ? 1 : UInt64(ExpertEstimate.RECURRENT_COPIES))
        let holders = light.isEmpty ? Array(0..<blocks) : light
        for block in holders { result[block] += state / UInt64(holders.count) }
        return (result, shortBytes)
    }

    static func bytes(_ info: GGUFInfo, contextLength: Int, step: Int = Int(FitNumbers.BATCH_SLOTS), countingAll: Bool = false) -> UInt64
    {
        layers(info, contextLength: contextLength, step: step, countingAll: countingAll).reduce(0, +)
    }
}

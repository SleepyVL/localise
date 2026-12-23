import Foundation

//The second GGUF file ("mmproj") that lets a model read pictures

struct PictureReader: Equatable
{
    var url: URL
    var sizeBytes: UInt64
    var projector = ""
    var width = 0
    var imageSize = 0
    var patchSize = 0
    var merge = 1 //This many squares, each way, become one token
    var headCount = 0
    var feedForward = 0

    var fileName: String { url.lastPathComponent }

    init?(url: URL, sizeBytes: UInt64, info: GGUFInfo)
    {
        guard info.architecture == "clip" else { return nil }
        //Older files without the flag were only for pictures
        if let flag = info.metadata["clip.has_vision_encoder"]
        {
            guard flag == .bool(true) else { return nil }
        }
        else if info.count(ofKey: "clip.vision.block_count") == 0 { return nil }
        self.url = url
        self.sizeBytes = sizeBytes
        projector = info.metadata["clip.vision.projector_type"]?.stringValue ?? info.metadata["clip.projector_type"]?.stringValue ?? ""
        //Limited, so a damaged header cannot ask for absurd sums
        func count(_ key: String, limit: Int) -> Int { min(info.count(ofKey: "clip.vision." + key), limit) }
        width = count("projection_dim", limit: 1 << 20)
        imageSize = count("image_size", limit: 1 << 14)
        patchSize = count("patch_size", limit: 1 << 10)
        merge = max(count("spatial_merge_size", limit: 16), 1)
        headCount = count("attention.head_count", limit: 1 << 10)
        feedForward = count("feed_forward_length", limit: 1 << 18)
    }

    //Without flash attention every square is compared with every other, which takes most of the memory
    func workingBytes(tokens: Int, flashAttention: Bool) -> UInt64
    {
        let own = merge == 1 && patchSize > 0 ? (imageSize / patchSize) * (imageSize / patchSize) : 0
        let squares = UInt64(min(max(own, max(tokens, 1) * merge * merge), 1 << 17))
        let heads = UInt64(headCount > 0 ? headCount : 16)
        let layer = UInt64(feedForward > 0 ? feedForward : 4096)
        return squares * layer * 8 + (flashAttention ? 0 : squares * squares * heads * 4)
    }

    //BF16 loses the least, and 32 bits is twice the size for the same answer
    var preference: Int { PictureReader.preference(HuggingFace.quantisation(of: fileName)) }

    static func preference(_ quantisation: String) -> Int
    {
        switch quantisation
        {
        case "BF16": return 0
        case "F16", "FP16": return 1
        case "F32", "FP32": return 3
        default: return 2
        }
    }
}

enum PictureReaders
{
    //The header cannot be read here, so it has to match by name or be the only model's
    static func listed(for fileName: String, among extras: [HFModelFile], models: [String]) -> HFModelFile?
    {
        let mine = words(of: fileName)
        let alone = models.allSatisfy { words(of: $0) == mine }
        let suitable = extras.filter
        { file in
            guard file.kind == .projector, HuggingFace.isWhole(file) else { return false }
            let named = words(of: file.name)
            return alone || (!named.isEmpty && named.isSubset(of: mine))
        }
        return suitable.min { (PictureReader.preference($0.quantisation), $0.size, $0.id) < (PictureReader.preference($1.quantisation), $1.size, $1.id) }
    }

    static func words(of fileName: String) -> Set<String>
    {
        var base = HuggingFace.splitPart(of: fileName)?.base ?? (fileName as NSString).deletingPathExtension
        let quantisation = HuggingFace.quantisation(of: fileName)
        if !quantisation.isEmpty, let range = base.range(of: quantisation, options: [.caseInsensitive, .backwards]) { base.removeSubrange(range) }
        let ignored: Set<String> = ["mmproj", "projector", "model", "vision", "encoder", "vit", "gguf", "ud", "i1", "f16", "bf16", "f32"]
        return Set(base.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)).subtracting(ignored)
    }

    //A reader with no model's name only counts when its width matches the model
    static func reader(for fileName: String, embeddingLength: Int, among found: [PictureReader], others: [String]) -> PictureReader?
    {
        let mine = words(of: fileName)
        let alone = others.allSatisfy { words(of: $0) == mine }
        let suitable = found.filter
        { reader in
            if alone { return true }
            let named = words(of: reader.fileName)
            if named.isEmpty { return reader.width > 0 && reader.width == embeddingLength }
            return named.isSubset(of: mine)
        }
        return suitable.min { ($0.preference, $0.sizeBytes, $0.fileName) < ($1.preference, $1.sizeBytes, $1.fileName) }
    }
}

struct PictureTuning: Equatable
{
    static let NORMAL_TOKENS = 384
    static let FULL_TOKENS = 1024

    //The engine sets aside far more memory if it is not given a limit
    var normalTokens = NORMAL_TOKENS
    var fullTokens = FULL_TOKENS
    var reservedTokens: Int?
    var onCard = true
    var workingBytes: UInt64?

    var fullTimes: Int { max(Int((Double(fullTokens) / Double(max(normalTokens, 1))).rounded()), 1) }

    func working(for reader: PictureReader, flashAttention: Bool) -> UInt64
    {
        max(workingBytes ?? 0, reader.workingBytes(tokens: max(fullTokens, reservedTokens ?? 0), flashAttention: flashAttention))
    }
}

struct PictureSizes: Equatable
{
    var normal = PictureTuning.NORMAL_TOKENS * 1024
    var full = PictureTuning.FULL_TOKENS * 1024

    init()
    {
    }

    //Other readers resize every picture themselves, so a smaller one saves no time
    init(tuning: PictureTuning, reader: PictureReader?)
    {
        var square = 32 * 32
        var least = 0
        if let reader, reader.patchSize > 0
        {
            if reader.merge > 1 { square = reader.patchSize * reader.merge * reader.patchSize * reader.merge }
            else { least = reader.imageSize * reader.imageSize }
        }
        normal = max(tuning.normalTokens * square, least)
        full = max(tuning.fullTokens * square, normal)
    }

    func limit(full wanted: Bool) -> Int { wanted ? full : normal }
}

struct PicturePlan: Equatable
{
    var path: String
    var fileBytes: UInt64
    var workingBytes: UInt64
    var onCard: Bool
    var maxTokens: Int
    var sizes = PictureSizes()
    var reason = ""

    var totalBytes: UInt64 { fileBytes + workingBytes }
}

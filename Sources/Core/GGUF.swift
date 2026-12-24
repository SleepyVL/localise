import Foundation

//Reads the header of a model file without loading the weights
//Never trust the file: check every length and offset against its size first

enum GGUFValue: Equatable
{
    case unsigned(UInt64)
    case signed(Int64)
    case float(Double)
    case bool(Bool)
    case string(String)
    case array(count: Int)
    case list([Int])

    var intValue: Int?
    {
        switch self
        {
        case .unsigned(let value): return Int(clamping: value)
        case .signed(let value): return Int(clamping: value)
        case .float(let value): return Int(exactly: value.rounded()) //nil for not-a-number and infinity
        default: return nil
        }
    }

    var numbers: [Int]?
    {
        if case .list(let value) = self { return value }
        return nil
    }

    //Some headers give one figure for each layer instead of one for all
    var largest: Int? { intValue ?? numbers?.max() }

    var stringValue: String?
    {
        if case .string(let value) = self { return value }
        return nil
    }
}

enum GGUFError: Error, Equatable
{
    case notGGUF
    case unsupportedVersion(UInt32)
    case truncated
    case badValueType(UInt32)
}

struct GGUFLayout: Equatable
{
    var blockBytes: [UInt64] = []
    var expertBytes: [UInt64] = []
    var inputBytes: UInt64 = 0 //The engine always keeps this in normal memory
    var perLayerTableBytes: UInt64 = 0 //Can be half the file, and stays in normal memory too
    var hasOutputTensor = false //When false the engine uses a copy of the token embedding
    var outputBytes: UInt64 = 0
    var tensorCount = 0
    var hasDraftBlock = false //Many files name a drafting block in the header and leave its weights out
    var chunkExpertBytes: UInt64 = 0 //Part of expertBytes that is never read from the SSD
    var largestBytes: UInt64 = 0 //The biggest single tensor of any layer
    var numbers: UInt64 = 0 //How many the weights hold, zero when not known

    var totalBytes: UInt64 { blockBytes.reduce(0, +) + inputBytes + perLayerTableBytes + outputBytes }
    var totalExpertBytes: UInt64 { expertBytes.reduce(0, +) }

    //Used when the tensor table could not be read
    static func even(fileBytes: UInt64, blocks: Int, expertShare: Double = 0) -> GGUFLayout
    {
        let count = max(blocks, 1)
        let each = fileBytes / UInt64(count + 1)
        var layout = GGUFLayout()
        layout.blockBytes = Array(repeating: each, count: count)
        layout.expertBytes = Array(repeating: UInt64(Double(each) * min(max(expertShare, 0), 1)), count: count)
        layout.outputBytes = fileBytes - each * UInt64(count)
        return layout
    }

    mutating func add(name: String, bytes: UInt64, numbers: UInt64 = 0)
    {
        tensorCount += 1
        self.numbers &+= numbers
        if name.hasPrefix("blk.") { largestBytes = max(largestBytes, bytes) }
        if name.contains(".nextn.") { hasDraftBlock = true }
        let pieces = name.split(separator: ".")
        if pieces.count >= 3, pieces[0] == "blk", let block = Int(pieces[1]), block >= 0, block < 4096
        {
            while blockBytes.count <= block
            {
                blockBytes.append(0)
                expertBytes.append(0)
            }
            blockBytes[block] += bytes
            if GGUFLayout.isExpertTensor(String(pieces[2]))
            {
                expertBytes[block] += bytes
                if pieces[2].hasSuffix("_chexps") { chunkExpertBytes += bytes }
            }
        }
        else if name.hasPrefix("token_embd") || name.hasPrefix("position_embd") || name.hasPrefix("token_types")
        {
            inputBytes += bytes
        }
        else if name.hasPrefix("per_layer_token_embd")
        {
            perLayerTableBytes += bytes
        }
        else
        {
            if name == "output.weight" { hasOutputTensor = true }
            outputBytes += bytes
        }
    }

    //Same pattern as --cpu-moe in llama.cpp: \.ffn_(up|down|gate|gate_up)_(ch|)exps
    static func isExpertTensor(_ part: String) -> Bool
    {
        guard part.hasPrefix("ffn_") else { return false }
        var middle = String(part.dropFirst(4))
        if middle.hasSuffix("_chexps") { middle.removeLast(7) }
        else if middle.hasSuffix("_exps") { middle.removeLast(5) }
        else { return false }
        return ["up", "down", "gate", "gate_up"].contains(middle)
    }
}

struct GGUFInfo: Equatable
{
    var fileBytes: UInt64 = 0
    var architecture = ""
    var name = ""
    var blockCount = 0
    var contextLength = 0
    var embeddingLength = 0
    var headCount = 0
    var headCountKV = 0
    var keyLength = 0
    var valueLength = 0
    var expertCount = 0
    var expertUsedCount = 0
    var nextnPredictLayers = 0 //Above zero when the file has its own drafting block
    var fileType: Int?
    var chatTemplate: String?
    var metadata: [String: GGUFValue] = [:]
    var layout: GGUFLayout?
    var partCount = 1
    var missingParts: [String] = []
    var shortBy: UInt64 = 0 //Bytes missing from the end of a part
    var shortPart = ""
    var unreadablePart = ""

    var bitsPerWeight: Double? { layout.flatMap { $0.numbers > 0 ? Double($0.totalBytes) * 8 / Double($0.numbers) : nil } }
    var past: [PastRun] = [] //What happened when this file was opened on this Mac before
    var tried: [PastRun] = [] //What has failed since Open was pressed

    //Every block plus the output layer
    var offloadableLayers: Int { blockCount > 0 ? blockCount + 1 : 0 }

    var supportsTools: Bool
    {
        guard let template = chatTemplate else { return false }
        return template.contains("tools") || template.contains("tool_call")
    }

    var isMixtureOfExperts: Bool { expertCount > 1 }

    //Taken from the weights where they are listed, as the header alone is often wrong about it
    var hasDraftBlock: Bool { layout.map { $0.tensorCount == 0 || $0.hasDraftBlock } ?? true }

    func count(ofKey key: String) -> Int
    {
        max(metadata[key]?.intValue ?? 0, 0)
    }

    //The file size can be wrong for a link, so never go below what the header lists
    var weightBytes: UInt64 { max(fileBytes, layout?.totalBytes ?? 0) }

    var loadBlocker: String?
    {
        if !missingParts.isEmpty
        {
            let names = missingParts.joined(separator: ", ")
            return "This model comes in \(partCount) parts and \(missingParts.count == 1 ? "one is" : "\(missingParts.count) are") missing: \(names). Download the model again to fetch the rest."
        }
        if !unreadablePart.isEmpty
        {
            return "\(unreadablePart) is not a readable part of this model. The download or copy did not finish, so fetch it again."
        }
        if shortBy > 0
        {
            return "\(shortPart.isEmpty ? "The file" : shortPart) is cut short: \(ByteText.string(shortBy)) is missing from the end. The download or copy did not finish, so fetch it again."
        }
        return nil
    }
}

//Reads a block at a time, so a 20 GB model is never loaded whole
final class GGUFReader
{
    private let handle: FileHandle
    private var buffer = Data()
    private var position = 0
    private let chunkSize = 1 << 20
    let fileSize: UInt64
    private(set) var offset: UInt64 = 0

    init(url: URL) throws
    {
        handle = try FileHandle(forReadingFrom: url)
        fileSize = (try? handle.seekToEnd()) ?? 0
        try handle.seek(toOffset: 0)
    }

    deinit
    {
        try? handle.close()
    }

    var remaining: UInt64 { fileSize > offset ? fileSize - offset : 0 }

    private func fill(_ count: Int) throws
    {
        if buffer.count - position >= count { return }
        if UInt64(count) > remaining { throw GGUFError.truncated }
        buffer.removeSubrange(0..<position)
        position = 0
        while buffer.count < count
        {
            guard let more = try handle.read(upToCount: max(chunkSize, count - buffer.count)), !more.isEmpty else
            {
                throw GGUFError.truncated
            }
            buffer.append(more)
        }
    }

    func bytes(_ count: Int) throws -> Data
    {
        guard count >= 0 else { throw GGUFError.truncated }
        try fill(count)
        let start = buffer.startIndex + position
        position += count
        offset += UInt64(count)
        return buffer.subdata(in: start..<(start + count))
    }

    func skip(_ count: UInt64) throws
    {
        if count > remaining { throw GGUFError.truncated } //Also rules out any overflow below
        let waiting = UInt64(buffer.count - position)
        if count <= waiting
        {
            position += Int(count)
            offset += count
            return
        }
        offset += count
        try handle.seek(toOffset: offset)
        buffer = Data()
        position = 0
    }

    func unsigned(_ size: Int) throws -> UInt64
    {
        let data = try bytes(size)
        var value: UInt64 = 0
        for (index, byte) in data.enumerated()
        {
            value |= UInt64(byte) << UInt64(8 * index)
        }
        return value
    }

    func string() throws -> String
    {
        let length = try unsigned(8)
        if length > 64 * 1024 * 1024 || length > remaining { throw GGUFError.truncated } //No real key or value is this long
        return String(decoding: try bytes(Int(length)), as: UTF8.self)
    }

    func skipString() throws
    {
        let length = try unsigned(8)
        try skip(length)
    }
}

enum GGUF
{
    //Bytes for each value type, by its number in the format
    private static let fixedSizes: [UInt32: Int] = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]
    private static let MAX_NESTING = 8
    private static let LONGEST_LIST: UInt64 = 4096
    private static let MAX_TENSORS: UInt64 = 1_000_000

    //llama.cpp's tensor type ids, with bytes for every block of so many numbers
    private static let tensorPacking: [UInt32: (bytes: UInt64, numbers: UInt64)] = [
        0: (4, 1), 1: (2, 1), 2: (18, 32), 3: (20, 32), 6: (22, 32), 7: (24, 32), 8: (34, 32), 9: (36, 32),
        10: (84, 256), 11: (110, 256), 12: (144, 256), 13: (176, 256), 14: (210, 256), 15: (292, 256),
        16: (66, 256), 17: (74, 256), 18: (98, 256), 19: (50, 256), 20: (18, 32), 21: (110, 256), 22: (82, 256),
        23: (136, 256), 24: (1, 1), 25: (2, 1), 26: (4, 1), 27: (8, 1), 28: (8, 1), 29: (56, 256), 30: (2, 1),
        34: (54, 256), 35: (66, 256), 39: (17, 32)
    ]

    private struct Part
    {
        var metadata: [String: GGUFValue] = [:]
        var tensors: [(name: String, bytes: UInt64, numbers: UInt64)] = []
        var fileSize: UInt64 = 0
        var expectedSize: UInt64 = 0 //Zero when it could not be worked out
    }

    //For a split model pass the first part, the others are found beside it
    static func read(url: URL) throws -> GGUFInfo
    {
        let real = url.resolvingSymlinksInPath() //A link would be measured as the link itself
        let first = try readPart(real, keepMetadata: true)
        var info = pick(from: first.metadata)
        var layout = GGUFLayout()
        for tensor in first.tensors { layout.add(name: tensor.name, bytes: tensor.bytes, numbers: tensor.numbers) }
        info.fileBytes = first.fileSize
        noteIfShort(first, name: url.lastPathComponent, into: &info)

        //Looks beside the name the user sees and beside the real file
        if let split = HuggingFace.splitPart(of: url.lastPathComponent), split.part == 1, split.total > 1
        {
            info.partCount = split.total
            for number in 2...split.total
            {
                let name = String(format: "%@-%05d-of-%05d.gguf", split.base, number, split.total)
                let candidates = [url.deletingLastPathComponent().appendingPathComponent(name).resolvingSymlinksInPath(),
                                  real.deletingLastPathComponent().appendingPathComponent(name)]
                guard let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else
                {
                    info.missingParts.append(name)
                    continue
                }
                if let part = try? readPart(found, keepMetadata: false)
                {
                    for tensor in part.tensors { layout.add(name: tensor.name, bytes: tensor.bytes, numbers: tensor.numbers) }
                    info.fileBytes += part.fileSize
                    noteIfShort(part, name: name, into: &info)
                }
                else
                {
                    info.fileBytes += size(of: found)
                    if info.unreadablePart.isEmpty { info.unreadablePart = name }
                }
            }
        }

        //With no output tensor, the engine puts a second copy of the embedding on the card
        if layout.tensorCount > 0
        {
            if !layout.hasOutputTensor { layout.outputBytes += layout.inputBytes }
            while layout.blockBytes.count < info.blockCount
            {
                layout.blockBytes.append(0)
                layout.expertBytes.append(0)
            }
            info.layout = layout
        }
        return info
    }

    static func size(of url: URL) -> UInt64
    {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        return (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    private static func noteIfShort(_ part: Part, name: String, into info: inout GGUFInfo)
    {
        guard info.shortBy == 0, part.expectedSize > part.fileSize else { return }
        info.shortBy = part.expectedSize - part.fileSize
        info.shortPart = name
    }

    private static func readPart(_ url: URL, keepMetadata: Bool) throws -> Part
    {
        let reader = try GGUFReader(url: url)
        let magic = try reader.bytes(4)
        guard magic == Data("GGUF".utf8) else { throw GGUFError.notGGUF }
        let version = UInt32(try reader.unsigned(4))
        guard version == 2 || version == 3 else { throw GGUFError.unsupportedVersion(version) }
        let tensorCount = try reader.unsigned(8)
        let pairCount = try reader.unsigned(8)
        //A pair takes at least 13 bytes and a tensor at least 25, so bigger counts are damage
        if pairCount > reader.remaining / 13 || tensorCount > min(reader.remaining / 25, MAX_TENSORS) { throw GGUFError.truncated }

        var part = Part()
        part.fileSize = reader.fileSize
        var alignment: UInt64 = 32
        for _ in 0..<pairCount
        {
            let key = try reader.string()
            let type = UInt32(try reader.unsigned(4))
            let value = try self.value(reader, type: type, depth: 0)
            if key == "general.alignment", let wanted = value.intValue, wanted > 0, wanted <= 1 << 20 { alignment = UInt64(wanted) }
            if keepMetadata { part.metadata[key] = value }
        }

        //A bad tensor table is not fatal, the planner uses an even split
        var known = true
        var end: UInt64 = 0
        var tensors: [(name: String, bytes: UInt64, numbers: UInt64)] = []
        tensors.reserveCapacity(Int(tensorCount))
        for _ in 0..<tensorCount
        {
            let name = try reader.string()
            let dimensions = try reader.unsigned(4)
            if dimensions > 8 { throw GGUFError.truncated }
            var count: UInt64 = 1
            for _ in 0..<dimensions
            {
                let (product, overflow) = count.multipliedReportingOverflow(by: try reader.unsigned(8))
                if overflow { throw GGUFError.truncated }
                count = product
            }
            let type = UInt32(try reader.unsigned(4))
            let offset = try reader.unsigned(8)
            guard let packing = tensorPacking[type] else
            {
                known = false
                tensors.append((name, 0, 0))
                continue
            }
            let blocks = count / packing.numbers + (count % packing.numbers == 0 ? 0 : 1)
            let (bytes, overflow) = blocks.multipliedReportingOverflow(by: packing.bytes)
            let (finish, overflowEnd) = offset.addingReportingOverflow(bytes)
            if overflow || overflowEnd { throw GGUFError.truncated }
            end = max(end, finish)
            tensors.append((name, bytes, count))
        }
        part.tensors = tensors

        //The weights start at the next multiple of the alignment
        if known, tensorCount > 0
        {
            let start = (reader.offset + alignment - 1) / alignment * alignment
            let (expected, overflow) = start.addingReportingOverflow(end)
            if overflow { throw GGUFError.truncated }
            part.expectedSize = expected
        }
        return part
    }

    private static func value(_ reader: GGUFReader, type: UInt32, depth: Int) throws -> GGUFValue
    {
        switch type
        {
        case 0, 2, 4, 10: return .unsigned(try reader.unsigned(fixedSizes[type]!))
        case 1: return .signed(Int64(Int8(truncatingIfNeeded: try reader.unsigned(1))))
        case 3: return .signed(Int64(Int16(truncatingIfNeeded: try reader.unsigned(2))))
        case 5: return .signed(Int64(Int32(truncatingIfNeeded: try reader.unsigned(4))))
        case 11: return .signed(Int64(bitPattern: try reader.unsigned(8)))
        case 6: return .float(Double(Float(bitPattern: UInt32(try reader.unsigned(4)))))
        case 12: return .float(Double(bitPattern: try reader.unsigned(8)))
        case 7: return .bool(try reader.unsigned(1) != 0)
        case 8: return .string(try reader.string())
        case 9:
            let itemType = UInt32(try reader.unsigned(4))
            let count = try reader.unsigned(8)
            if let size = fixedSizes[itemType]
            {
                let (total, overflow) = count.multipliedReportingOverflow(by: UInt64(size))
                if overflow || total > reader.remaining { throw GGUFError.truncated }
                if count <= LONGEST_LIST, itemType != 6, itemType != 12
                {
                    return .list(try (0..<count).map
                    { _ in
                        let item = try value(reader, type: itemType, depth: depth + 1)
                        return item == .bool(true) ? 1 : (item.intValue ?? 0)
                    })
                }
                try reader.skip(total)
            }
            else if itemType == 8
            {
                if count > reader.remaining / 8 { throw GGUFError.truncated } //Every string has an 8 byte length
                for _ in 0..<count { try reader.skipString() }
            }
            else if itemType == 9
            {
                //Limits lists inside lists, as a damaged file could nest them without end
                if depth >= MAX_NESTING || count > reader.remaining / 12 { throw GGUFError.truncated }
                for _ in 0..<count { _ = try value(reader, type: 9, depth: depth + 1) }
            }
            else
            {
                throw GGUFError.badValueType(itemType)
            }
            return .array(count: Int(clamping: count))
        default:
            throw GGUFError.badValueType(type)
        }
    }

    static func pick(from metadata: [String: GGUFValue]) -> GGUFInfo
    {
        var info = GGUFInfo()
        info.metadata = metadata
        info.architecture = metadata["general.architecture"]?.stringValue ?? ""
        info.name = metadata["general.name"]?.stringValue ?? ""
        info.fileType = metadata["general.file_type"]?.intValue
        info.chatTemplate = metadata["tokenizer.chat_template"]?.stringValue

        //Keys start with the family name, such as "qwen2.block_count"
        //Counts are limited so a damaged header cannot ask for silly amounts of memory
        let prefix = info.architecture
        func count(_ key: String, limit: Int) -> Int
        {
            min(max(metadata["\(prefix).\(key)"]?.largest ?? 0, 0), limit)
        }
        info.blockCount = count("block_count", limit: 4096)
        info.contextLength = count("context_length", limit: 1 << 30)
        info.embeddingLength = count("embedding_length", limit: 1 << 20)
        info.headCount = count("attention.head_count", limit: 1 << 16)
        info.headCountKV = metadata["\(prefix).attention.head_count_kv"] == nil ? info.headCount : count("attention.head_count_kv", limit: 1 << 16)
        info.keyLength = count("attention.key_length", limit: 1 << 20)
        info.valueLength = count("attention.value_length", limit: 1 << 20)
        info.expertCount = count("expert_count", limit: 1 << 16)
        info.expertUsedCount = count("expert_used_count", limit: 1 << 16)
        info.nextnPredictLayers = count("nextn_predict_layers", limit: 4096)
        return info
    }
}

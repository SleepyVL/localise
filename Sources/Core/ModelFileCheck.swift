import Foundation

//Finds the least size a GGUF file can be from its header, so a cut off download is noticed
//Every length and count is untrusted: a damaged file must give an error, never a crash

struct ModelFileCheck: Equatable
{
    var neededBytes: UInt64
    var tensorCount: Int

    enum Problem: Error, Equatable
    {
        case notGGUF
        case damaged(String)
    }

    //Values in a block and bytes in a block, by ggml's type numbers
    private static let blocks: [UInt32: (UInt64, UInt64)] = [
        0: (1, 4), 1: (1, 2), 2: (32, 18), 3: (32, 20), 6: (32, 22), 7: (32, 24), 8: (32, 34), 9: (32, 36),
        10: (256, 84), 11: (256, 110), 12: (256, 144), 13: (256, 176), 14: (256, 210), 15: (256, 292),
        16: (256, 66), 17: (256, 74), 18: (256, 98), 19: (256, 50), 20: (32, 18), 21: (256, 110), 22: (256, 82),
        23: (256, 136), 24: (1, 1), 25: (1, 2), 26: (1, 4), 27: (1, 8), 28: (1, 8), 29: (256, 56), 30: (1, 2),
        34: (256, 54), 35: (256, 66)
    ]
    private static let fixedSizes: [UInt32: UInt64] = [0: 1, 1: 1, 2: 2, 3: 2, 4: 4, 5: 4, 6: 4, 7: 1, 10: 8, 11: 8, 12: 8]

    //The app reads these as whole numbers, so anything else means a damaged header
    private static let countedKeys = [".block_count", ".context_length", ".embedding_length", ".attention.head_count",
                                      ".attention.head_count_kv", ".attention.key_length", ".attention.value_length"]

    static func inspect(url: URL, fileBytes: UInt64) throws -> ModelFileCheck
    {
        let reader: GGUFReader
        do { reader = try GGUFReader(url: url) }
        catch { throw Problem.damaged("The file could not be opened.") }
        var used: UInt64 = 0

        func number(_ size: Int) throws -> UInt64
        {
            guard used + UInt64(size) <= fileBytes else { throw Problem.damaged("The header is cut short.") }
            used += UInt64(size)
            do { return try reader.unsigned(size) }
            catch { throw Problem.damaged("The header is cut short.") }
        }
        func skip(_ count: UInt64) throws
        {
            guard count <= fileBytes - used else { throw Problem.damaged("A length in the header runs past the end of the file.") }
            used += count
            do { try reader.skip(count) }
            catch { throw Problem.damaged("The header is cut short.") }
        }
        func text() throws -> String
        {
            let length = try number(8)
            guard length <= 1 << 20, length <= fileBytes - used else { throw Problem.damaged("A name in the header is impossibly long.") }
            used += length
            do { return String(decoding: try reader.bytes(Int(length)), as: UTF8.self) }
            catch { throw Problem.damaged("The header is cut short.") }
        }

        guard fileBytes >= 24 else { throw Problem.notGGUF }
        let magic = (try? reader.bytes(4)) ?? Data()
        used = 4
        guard magic == Data("GGUF".utf8) else { throw Problem.notGGUF }
        let version = try number(4)
        guard version == 2 || version == 3 else { throw Problem.damaged("GGUF version \(version) is not one this app reads.") }
        let tensorCount = try number(8)
        let pairCount = try number(8)
        //Every tensor and pair takes a few bytes, so the counts have a limit
        guard tensorCount <= fileBytes / 24, pairCount <= fileBytes / 12 else { throw Problem.damaged("The header's counts are impossible.") }

        var alignment: UInt64 = 32
        for _ in 0..<pairCount
        {
            let key = try text()
            let type = UInt32(truncatingIfNeeded: try number(4))
            if let size = fixedSizes[type]
            {
                let raw = try number(Int(size))
                if key == "general.alignment", type == 4, raw > 0, raw <= 1 << 20 { alignment = raw }
                if type == 6 || type == 12, key == "general.file_type" || countedKeys.contains(where: { key.hasSuffix($0) })
                {
                    let value = type == 6 ? Double(Float(bitPattern: UInt32(truncatingIfNeeded: raw))) : Double(bitPattern: raw)
                    guard value.isFinite, abs(value) < 9e18 else { throw Problem.damaged("The header holds a number that is not a number (\(key)).") }
                }
            }
            else if type == 8
            {
                try skip(try number(8))
            }
            else if type == 9
            {
                let itemType = UInt32(truncatingIfNeeded: try number(4))
                let count = try number(8)
                if let size = fixedSizes[itemType]
                {
                    let (bytes, overflow) = count.multipliedReportingOverflow(by: size)
                    guard !overflow else { throw Problem.damaged("A list in the header is impossibly long.") }
                    try skip(bytes)
                }
                else if itemType == 8
                {
                    guard count <= (fileBytes - used) / 8 else { throw Problem.damaged("A list in the header is impossibly long.") }
                    for _ in 0..<count { try skip(try number(8)) }
                }
                else
                {
                    throw Problem.damaged("The header holds a kind of list this app does not read.")
                }
            }
            else
            {
                throw Problem.damaged("The header holds a kind of value this app does not read.")
            }
        }

        var furthest: UInt64 = 0
        for _ in 0..<tensorCount
        {
            try skip(try number(8))
            let dimensions = try number(4)
            guard dimensions <= 8 else { throw Problem.damaged("A tensor has an impossible shape.") }
            var values: UInt64 = 1
            for _ in 0..<dimensions
            {
                let (product, overflow) = values.multipliedReportingOverflow(by: try number(8))
                guard !overflow else { throw Problem.damaged("A tensor has an impossible shape.") }
                values = product
            }
            let type = UInt32(truncatingIfNeeded: try number(4))
            let offset = try number(8)
            var bytes: UInt64 = 1 //An unknown type still has to start inside the file
            if let (perBlock, blockBytes) = blocks[type]
            {
                let (size, overflow) = (values / perBlock).multipliedReportingOverflow(by: blockBytes)
                guard !overflow else { throw Problem.damaged("A tensor has an impossible size.") }
                bytes = size
            }
            let (end, overflow) = offset.addingReportingOverflow(bytes)
            guard !overflow else { throw Problem.damaged("A tensor has an impossible position.") }
            furthest = max(furthest, end)
        }

        let dataStart = tensorCount == 0 ? used : (used + alignment - 1) / alignment * alignment
        let (needed, overflow) = dataStart.addingReportingOverflow(furthest)
        guard !overflow else { throw Problem.damaged("A tensor has an impossible position.") }
        return ModelFileCheck(neededBytes: needed, tensorCount: Int(clamping: tensorCount))
    }
}

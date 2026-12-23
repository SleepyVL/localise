import Foundation
import CommonCrypto

//A SHA-256 sum that can be saved and carried on later, so a big download is not read twice

struct RunningSHA256
{
    private var context = CC_SHA256_CTX()
    private(set) var byteCount: Int64 = 0

    init()
    {
        CC_SHA256_Init(&context)
    }

    struct Saved: Codable, Equatable
    {
        var byteCount: Int64
        var state: Data
        var seal: String
    }

    //The state is raw memory that could do anything if damaged or from another macOS version, so check the seal first
    private static func seal(_ state: Data, _ byteCount: Int64) -> String
    {
        var sum = RunningSHA256()
        sum.update(state)
        sum.update(Data("\(byteCount) \(ProcessInfo.processInfo.operatingSystemVersionString)".utf8))
        return sum.hex()
    }

    var saved: Saved
    {
        let state = withUnsafeBytes(of: context) { Data($0) }
        return Saved(byteCount: byteCount, state: state, seal: Self.seal(state, byteCount))
    }

    //nil if this Mac did not write it, then the file is read again from the start
    init?(_ saved: Saved)
    {
        guard saved.state.count == MemoryLayout<CC_SHA256_CTX>.size, saved.byteCount >= 0,
              saved.seal == Self.seal(saved.state, saved.byteCount) else { return nil }
        _ = withUnsafeMutableBytes(of: &context) { saved.state.copyBytes(to: $0) }
        byteCount = saved.byteCount
    }

    mutating func update(_ data: Data)
    {
        data.withUnsafeBytes
        { (buffer: UnsafeRawBufferPointer) in
            var offset = 0
            //CC_LONG is 32-bit, so a large block goes in pieces
            while offset < buffer.count
            {
                let count = min(buffer.count - offset, 1 << 30)
                _ = CC_SHA256_Update(&context, buffer.baseAddress! + offset, CC_LONG(count))
                offset += count
            }
        }
        byteCount += Int64(data.count)
    }

    func hex() -> String
    {
        var copy = context
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
        _ = CC_SHA256_Final(&digest, &copy)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    mutating func update(fromFile url: URL, from start: Int64, to end: Int64, shouldStop: () -> Bool = { false }) throws -> Bool
    {
        guard end > start else { return true }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(start))
        var position = start
        while position < end
        {
            if shouldStop() { return false }
            let wanted = Int(min(Int64(4 << 20), end - position))
            guard let block = try handle.read(upToCount: wanted), !block.isEmpty else
            {
                throw CocoaError(.fileReadCorruptFile)
            }
            update(block)
            position += Int64(block.count)
        }
        return true
    }

    static func ofFile(_ url: URL, shouldStop: () -> Bool = { false }) throws -> String?
    {
        guard let size = ModelPaths.fileSize(url) else { throw CocoaError(.fileReadNoSuchFile) }
        var sum = RunningSHA256()
        guard try sum.update(fromFile: url, from: 0, to: Int64(size), shouldStop: shouldStop) else { return nil }
        return sum.hex()
    }
}

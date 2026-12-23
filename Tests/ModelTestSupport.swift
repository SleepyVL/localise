import Foundation

enum FakeModel
{
    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data
    {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func text(_ value: String) -> Data
    {
        bytes(UInt64(value.utf8.count)) + Data(value.utf8)
    }

    //The header says how long the file is, so cutting the end off looks like half a download
    static func gguf(values: Int = 256, fileType: UInt32? = nil, blockCount: UInt32 = 4, seed: Int = 1, width: UInt32? = nil, template: String? = nil) -> Data
    {
        var pairs: [Data] = []
        pairs.append(text("general.architecture") + bytes(UInt32(8)) + text("llama"))
        pairs.append(text("llama.block_count") + bytes(UInt32(4)) + bytes(blockCount))
        pairs.append(text("llama.context_length") + bytes(UInt32(4)) + bytes(UInt32(4096)))
        if let width { pairs.append(text("llama.embedding_length") + bytes(UInt32(4)) + bytes(width)) }
        if let template { pairs.append(text("tokenizer.chat_template") + bytes(UInt32(8)) + text(template)) }
        if let fileType { pairs.append(text("general.file_type") + bytes(UInt32(4)) + bytes(fileType)) }

        var data = Data("GGUF".utf8)
        data.append(bytes(UInt32(3)))
        data.append(bytes(UInt64(values > 0 ? 1 : 0)))
        data.append(bytes(UInt64(pairs.count)))
        for pair in pairs { data.append(pair) }
        if values > 0
        {
            data.append(text("weights"))
            data.append(bytes(UInt32(1))) //One dimension
            data.append(bytes(UInt64(values)))
            data.append(bytes(UInt32(0))) //32-bit floats
            data.append(bytes(UInt64(0))) //Starts at the beginning of the data
            while data.count % 32 != 0 { data.append(0) }
            //Bytes that differ everywhere, so a bad join would show
            var body = Data(capacity: values * 4)
            for index in 0..<(values * 4) { body.append(UInt8(truncatingIfNeeded: index &* 31 &+ index / 251 &+ seed)) }
            data.append(body)
        }
        return data
    }

    //nil leaves the vision line out, as old files do
    static func projector(width: UInt32 = 1024, vision: Bool? = true, blocks: UInt32 = 27) -> Data
    {
        var pairs = [text("general.architecture") + bytes(UInt32(8)) + text("clip"),
                     text("clip.projector_type") + bytes(UInt32(8)) + text("qwen3vl_merger")]
        if let vision { pairs.append(text("clip.has_vision_encoder") + bytes(UInt32(7)) + Data([vision ? 1 : 0])) }
        let numbers: [(String, UInt32)] = [("projection_dim", width), ("image_size", 768), ("patch_size", 16), ("spatial_merge_size", 2),
                                           ("attention.head_count", 16), ("feed_forward_length", 4304), ("block_count", blocks)]
        for (key, value) in numbers where vision != false { pairs.append(text("clip.vision." + key) + bytes(UInt32(4)) + bytes(value)) }
        var data = Data("GGUF".utf8) + bytes(UInt32(3)) + bytes(UInt64(1)) + bytes(UInt64(pairs.count))
        for pair in pairs { data.append(pair) }
        data.append(text("v.weights") + bytes(UInt32(1)) + bytes(UInt64(256)) + bytes(UInt32(0)) + bytes(UInt64(0)))
        while data.count % 32 != 0 { data.append(0) }
        return data + Data(repeating: 7, count: 1024)
    }

    static func write(_ data: Data, to url: URL) throws
    {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }
}

func waitUntil(_ seconds: Double, _ condition: () -> Bool) async -> Bool
{
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline
    {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

func filesUnder(_ folder: URL) -> [String]
{
    guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
    var found: [String] = []
    for case let file as URL in walker where (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    {
        found.append(file.pathComponents.dropFirst(folder.pathComponents.count).joined(separator: "/"))
    }
    return found.sorted()
}

//The stub file server in its Hugging Face mode
final class StubHub
{
    let root: URL
    let log: URL
    let server: StubServer
    var host: String { "http://127.0.0.1:\(server.port)" }

    init?(_ label: String)
    {
        let folder = temporaryFolder(label)
        root = folder.appendingPathComponent("hub", isDirectory: true)
        log = folder.appendingPathComponent("requests.log")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let started = StubServer(script: "stub_file_server.py", arguments: ["--hub", root.path, log.path]) else { return nil }
        server = started
    }

    func add(_ repo: String, _ path: String, _ data: Data)
    {
        try? FakeModel.write(data, to: root.appendingPathComponent(repo).appendingPathComponent(path))
    }

    //An empty list puts the server back to normal
    func setFaults(_ faults: [String: Any])
    {
        let file = root.appendingPathComponent("faults.json")
        if faults.isEmpty { try? FileManager.default.removeItem(at: file) }
        else { try? JSONSerialization.data(withJSONObject: faults).write(to: file, options: .atomic) }
    }

    func requests(containing text: String = "") -> [String]
    {
        let lines = ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        return lines.filter { !$0.contains("/api/") && (text.isEmpty || $0.contains(text)) }
    }

    func stop()
    {
        server.stop()
    }
}

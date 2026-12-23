import AppKit

//Made up data for the snapshots. Nothing here uses the network or the real data folder

enum SnapshotFixture
{
    static let RAM_BYTES: UInt64 = 64 * 1024 * 1024 * 1024
    static let VRAM_MB = 8192
    static let SPEED = MemorySpeed(chip: "Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz", model: MemorySpeed.MEASURED_ON)
    static let GIGABYTE: UInt64 = 1_000_000_000

    static var engine: Engine
    {
        let manifest = EngineManifest(id: "macos-x86_64-vulkan", arch: EngineCatalogue.currentArch, backend: "vulkan",
                                      llamaCppVersion: "b0000", server: "bin/llama-server", env: nil,
                                      defaultArgs: ["--flash-attn", "off"], gpu: .init(vramMB: VRAM_MB),
                                      notes: "Sample engine drawn in the snapshots. It does not exist on disk.")
        return Engine(manifest: manifest, folder: URL(fileURLWithPath: "/Applications/Localise.app/Contents/Resources/Engines/macos-x86_64-vulkan"))
    }

    //Only the processor type is changed. Empty when the app was built without these engines
    static func layeredEngines(home: URL) -> [Engine]
    {
        ["macos-x86_64-vulkan", "macos-x86_64-metal-tier"].compactMap
        { id in
            guard let folder = Bundle.main.resourceURL?.appendingPathComponent("Engines/\(id)"),
                  let data = try? Data(contentsOf: folder.appendingPathComponent("engine.json")),
                  var manifest = try? JSONDecoder().decode(EngineManifest.self, from: data) else { return nil }
            manifest.arch = EngineCatalogue.currentArch
            let engine = Engine(manifest: manifest, folder: home.appendingPathComponent("sample-engines/\(id)"))
            try? FileManager.default.createDirectory(at: engine.serverURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: engine.serverURL.path, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
            return engine
        }
    }

    static func buildLayered(home: URL)
    {
        buildEmpty(home: home)
        var header = GGUFWriter()
        let kind = "qwen4exp"
        header.string("general.architecture", kind)
        header.string("general.name", "Beacon 35B A3B")
        for (key, value) in [("block_count", 48), ("context_length", 262144), ("embedding_length", 2048), ("attention.head_count", 32),
                             ("attention.head_count_kv", 4), ("expert_count", 128), ("expert_used_count", 8), ("nextn_predict_layers", 1)]
        {
            header.number("\(kind).\(key)", UInt32(value))
        }
        header.string("tokenizer.chat_template", "{% if tools %}{{ tools }}{% endif %}{{ messages }}")
        stretch(home.appendingPathComponent("models/harbour-labs/Beacon-35B-A3B-GGUF/Beacon-35B-A3B-UD-Q4_K_M.gguf"), header: header.data, size: 21_300_000_000)
    }

    static func buildVision(home: URL, now: Date) -> PreparedPicture?
    {
        buildEmpty(home: home)
        writeSkills(home: home)
        writeTools(home: home)
        writeSettings(home: home)
        let models = home.appendingPathComponent("models/quayside")
        writeSeeing(models.appendingPathComponent("Lantern-7B-GGUF"), model: "Lantern-7B-Q4_K_M.gguf", size: 4_400_000_000, reader: "mmproj-BF16.gguf", readerSize: 902_822_144)
        writeSeeing(models.appendingPathComponent("Heron-4B-GGUF"), model: "Heron-4B-Q4_K_M.gguf", size: 2_500_000_000, reader: nil)

        guard let picture = try? PicturePreparer.prepare(samplePicture(), name: "harbour-takings.png") else { return nil }
        let store = ConversationStore(folder: home.appendingPathComponent("conversations"))
        var chat = Conversation()
        chat.title = "Which month did best?"
        chat.created = now.addingTimeInterval(-190)
        chat.updated = chat.created
        guard let saved = try? store.pictures.save(picture, in: chat.id) else { return nil }
        chat.messages.append(ChatMessage(role: .user, content: "Which month did best, and by how much?", pictures: [saved]))
        var answer = ChatMessage(role: .assistant, content: "**June** did best. Its bar is about a third taller than the next one, which is August.")
        answer.modelName = "Lantern-7B-Q4_K_M"
        answer.stats = MessageStats(tokensPerSecond: 31.2, timeToFirstTokenMS: 16300, predictedTokens: 24, promptTokens: 402, stopReason: "Finished")
        chat.messages.append(answer)
        store.save(chat)
        return picture
    }

    //With no size the file is only a header
    static func writeSeeing(_ folder: URL, model: String, size: UInt64? = nil, reader: String?, readerSize: UInt64? = nil)
    {
        var header = GGUFWriter()
        header.string("general.architecture", "llama")
        for (key, value) in [("block_count", 32), ("context_length", 131072), ("embedding_length", 2560), ("attention.head_count", 32), ("attention.head_count_kv", 8)]
        {
            header.number("llama.\(key)", UInt32(value))
        }
        header.string("tokenizer.chat_template", "{% if enable_thinking %}<think>{% endif %}<|image_pad|>{% if tools %}{{ tools }}{% endif %}{{ messages }}{% if reasoning_effort not in ('xhigh', 'high', 'low', 'off') %}{% endif %}{% set effort = reasoning_effort if reasoning_effort is not none else 'high' %}")
        stretch(folder.appendingPathComponent(model), header: header.data, size: size ?? UInt64(header.data.count))
        guard let reader else { return }
        var clip = GGUFWriter()
        clip.string("general.architecture", "clip")
        clip.string("clip.projector_type", "qwen3vl_merger")
        for (key, value) in [("projection_dim", 2560), ("image_size", 768), ("patch_size", 16), ("spatial_merge_size", 2), ("attention.head_count", 16),
                             ("feed_forward_length", 4304), ("block_count", 27)] { clip.number("clip.vision.\(key)", UInt32(value)) }
        stretch(folder.appendingPathComponent(reader), header: clip.data, size: readerSize ?? UInt64(clip.data.count))
    }

    //Drawn here, so no picture has to be shipped
    static func samplePicture() -> Data
    {
        let (width, height) = (1600, 1000)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(srgbRed: 0.96, green: 0.95, blue: 0.92, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.82, green: 0.81, blue: 0.78, alpha: 1))
        for line in 1...4 { context.fill(CGRect(x: 100, y: 100 + line * 180, width: 1400, height: 3)) }
        for (index, value) in [310, 420, 380, 780, 510, 590].enumerated()
        {
            context.setFillColor(index == 3 ? CGColor(srgbRed: 0.85, green: 0.42, blue: 0.25, alpha: 1) : CGColor(srgbRed: 0.22, green: 0.42, blue: 0.52, alpha: 1))
            context.fill(CGRect(x: 150 + index * 225, y: 100, width: 150, height: value))
        }
        guard let image = context.makeImage() else { return Data() }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) ?? Data()
    }

    static func build(home: URL, now: Date)
    {
        try? FileManager.default.removeItem(at: home)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        writeModels(home: home)
        writeConversations(home: home, now: now)
        writeSkills(home: home)
        writeTools(home: home)
        writeSettings(home: home)
    }

    static func buildEmpty(home: URL)
    {
        try? FileManager.default.removeItem(at: home)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    //A real GGUF header stretched to full size, which takes no disk space
    private static func writeModels(home: URL)
    {
        let models = home.appendingPathComponent("models")
        model(models.appendingPathComponent("northwind/Compass-3B-GGUF/Compass-3B-Q4_K_M.gguf"),
              name: "Compass 3B", blocks: 28, context: 32768, size: 2 * GIGABYTE)
        model(models.appendingPathComponent("northwind/Compass-8B-GGUF/Compass-8B-Q5_K_M.gguf"),
              name: "Compass 8B", blocks: 32, context: 131072, size: 5_700_000_000)
        let split = models.appendingPathComponent("harbour-labs/Atlas-35B-GGUF/UD-Q4_K_M")
        model(split.appendingPathComponent("Atlas-35B-UD-Q4_K_M-00001-of-00002.gguf"),
              name: "Atlas 35B", blocks: 40, context: 262144, size: 23_600_000_000)
        //The second part needs its own header or it counts as unreadable
        var second = GGUFWriter()
        second.string("general.architecture", "llama")
        stretch(split.appendingPathComponent("Atlas-35B-UD-Q4_K_M-00002-of-00002.gguf"), header: second.data, size: 11_500_000_000)

        model(models.appendingPathComponent("harbour-labs/Pilot-12B-GGUF/Pilot-12B-Q4_K_M-00001-of-00002.gguf"),
              name: "Pilot 12B", blocks: 36, context: 65536, size: 4_100_000_000)

        let partial = models.appendingPathComponent("northwind/Compass-14B-GGUF/Compass-14B-Q4_K_M.gguf")
        stretch(partial.appendingPathExtension("part"), header: Data(), size: 3_300_000_000)
        let note = PartialInfo(url: "https://huggingface.co/northwind/Compass-14B-GGUF/resolve/main/Compass-14B-Q4_K_M.gguf",
                               etag: "\"sample\"", total: 8_900_000_000)
        try? JSONEncoder().encode(note).write(to: partial.appendingPathExtension("part.json"))
    }

    private static func model(_ url: URL, name: String, blocks: Int, context: Int, size: UInt64)
    {
        var header = GGUFWriter()
        header.string("general.architecture", "llama")
        header.string("general.name", name)
        header.number("llama.block_count", UInt32(blocks))
        header.number("llama.context_length", UInt32(context))
        header.number("llama.embedding_length", 4096)
        header.number("llama.attention.head_count", 32)
        header.number("llama.attention.head_count_kv", 8)
        header.number("llama.attention.key_length", 128)
        header.number("llama.attention.value_length", 128)
        header.string("tokenizer.chat_template", "{% if tools %}{{ tools }}{% endif %}{{ messages }}")
        stretch(url, header: header.data, size: size)
    }

    private static func stretch(_ url: URL, header: Data, size: UInt64)
    {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? header.write(to: url)
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        try? handle.truncate(atOffset: size)
        try? handle.close()
    }

    //Dated back from now, so the ages read the same every run
    private static func writeConversations(home: URL, now: Date)
    {
        let store = ConversationStore(folder: home.appendingPathComponent("conversations"))
        let model = "Compass-3B-Q4_K_M"

        var rich = Conversation()
        rich.title = "Summarise my notes on the bridge trip"
        rich.created = now.addingTimeInterval(-190)
        rich.updated = now.addingTimeInterval(-190)
        rich.messages.append(ChatMessage(role: .user, content: "Summarise my notes on the bridge trip, then show the costs as a table and give me a small function that adds them up."))
        var first = ChatMessage(role: .assistant)
        first.modelName = model
        first.reasoning = "The user wants a summary of a note. I should look at which notes exist, then read the one about the bridge trip before answering."
        first.toolCalls = [ToolCall(id: "call_1", name: "notes__read_note", arguments: "{\"name\":\"bridge-trip\"}")]
        first.stats = MessageStats(tokensPerSecond: 48.9, timeToFirstTokenMS: 412, predictedTokens: 61, promptTokens: 318, stopReason: "Tool call")
        rich.messages.append(first)
        var result = ChatMessage(role: .tool, content: "Bridge trip, Saturday. Train 08:14 from Temple Meads. Walk the towpath to the suspension bridge. Lunch at the cafe by the lock. Costs: train 18.40, lunch 12.50, museum 9.00.")
        result.toolCallID = "call_1"
        result.toolName = "notes__read_note"
        rich.messages.append(result)
        var answer = ChatMessage(role: .assistant)
        answer.modelName = model
        answer.reasoning = "I have the note. Summarise it in a few bullet points, put the three costs in a table with a total, and write a short function."
        answer.content = """
        ## Bridge trip

        A day out on **Saturday**, by train and on foot:

        - Catch the 08:14 train from Temple Meads
        - Walk the towpath to the suspension bridge
        - Lunch at the cafe by the lock

        | Item | Cost |
        | --- | --- |
        | Train | 18.40 |
        | Lunch | 12.50 |
        | Museum | 9.00 |
        | **Total** | **39.90** |

        A function that adds the costs:

        ```python
        def total(costs):
            return round(sum(costs), 2)

        print(total([18.40, 12.50, 9.00]))
        ```

        > The museum is the only part that needs booking ahead.
        """
        answer.stats = MessageStats(tokensPerSecond: 49.5, timeToFirstTokenMS: 96, predictedTokens: 214, promptTokens: 402, stopReason: "Finished")
        rich.messages.append(answer)
        store.save(rich)

        let others: [(String, String, TimeInterval)] = [
            ("Explain what a mutex is", "A mutex is a lock that lets only one thread into a piece of code at a time.", 1510),
            ("Regular expression for UK postcodes", "A pattern that covers the common formats is `^[A-Z]{1,2}[0-9][A-Z0-9]? ?[0-9][A-Z]{2}$`.", 5400),
            ("Plan a revision timetable", "Split the week into four blocks of two hours and keep one evening free.", 15600),
            ("Why is my loop off by one?", "The range stops one short because the upper bound is exclusive.", 40800)
        ]
        for (title, reply, age) in others
        {
            var chat = Conversation()
            chat.title = title
            chat.created = now.addingTimeInterval(-age)
            chat.updated = now.addingTimeInterval(-age)
            chat.messages.append(ChatMessage(role: .user, content: title))
            var message = ChatMessage(role: .assistant, content: reply)
            message.modelName = model
            message.stats = MessageStats(tokensPerSecond: 50.2, timeToFirstTokenMS: 120, predictedTokens: 42, promptTokens: 20, stopReason: "Finished")
            chat.messages.append(message)
            store.save(chat)
        }
    }

    private static func writeSkills(home: URL)
    {
        let store = SkillStore(folder: home.appendingPathComponent("skills"))
        _ = try? store.create(name: "commit-message", description: "Use when the user asks for a git commit message.",
                              body: "Write the message in the imperative mood and keep the first line under 60 characters.\n\n- Say what changed and why\n- Leave out how")
        _ = try? store.create(name: "meeting-notes", description: "Use when the user pastes rough notes from a meeting.",
                              body: "Turn the notes into three sections: decisions, actions with an owner each, and open questions.")
        _ = try? store.create(name: "bug-report", description: "Use when the user describes a bug and wants it written up.",
                              body: "Write steps to reproduce, what was expected and what happened instead.")
    }

    private static func writeTools(home: URL)
    {
        let script = home.appendingPathComponent("sample_tools.py")
        try? SERVER_SCRIPT.write(to: script, atomically: true, encoding: .utf8)
        let config = """
        {
          "mcpServers": {
            "notes": { "command": "/usr/bin/python3", "args": ["\(script.path)"] },
            "calendar": { "command": "/usr/bin/python3", "args": ["\(script.path)"], "disabled": true },
            "weather": { "command": "/sample/missing-weather-server" }
          }
        }
        """
        try? config.write(to: home.appendingPathComponent("mcp.json"), atomically: true, encoding: .utf8)
    }

    private static func writeSettings(home: URL)
    {
        var settings = AppSettings()
        settings.enabledSkills = ["commit-message", "meeting-notes"]
        settings.alwaysAllowedTools = ["notes:list_notes"]
        settings.save(to: home.appendingPathComponent("settings.json"))
    }

    static var searchResults: [HFModel]
    {
        let names = [("harbour-labs/Atlas-35B-GGUF", 412_300, 2140), ("northwind/Compass-8B-GGUF", 268_900, 1312),
                     ("northwind/Compass-3B-GGUF", 190_450, 903), ("northwind/Compass-14B-GGUF", 122_800, 640),
                     ("quayside/Lantern-7B-Instruct-GGUF", 98_200, 511), ("harbour-labs/Atlas-12B-GGUF", 77_640, 402),
                     ("fenland/Heron-4B-GGUF", 51_300, 288), ("quayside/Lantern-22B-GGUF", 40_120, 173),
                     ("fenland/Heron-1B-GGUF", 22_900, 96), ("moorgate/Kestrel-Coder-9B-GGUF", 18_400, 81)]
        let items = names.map { "{\"id\":\"\($0.0)\",\"downloads\":\($0.1),\"likes\":\($0.2),\"tags\":[\"gguf\"],\"pipeline_tag\":\"text-generation\"}" }
        return (try? HuggingFace.decodeSearch(Data("[\(items.joined(separator: ","))]".utf8))) ?? []
    }

    static let FILES_REPO = "harbour-labs/Atlas-35B-GGUF"

    static var repoFiles: [HFModelFile] { HuggingFace.modelFiles(from: listing) }
    static var repoExtras: [HFModelFile] { HuggingFace.extraFiles(from: listing) }

    static var visionInfo: HFRepoInfo
    {
        var info = HFRepoInfo(id: FILES_REPO)
        info.licence = "apache-2.0"
        info.contextLength = 262144
        info.pipelineTag = "image-text-to-text"
        info.chatTemplate = "{% if enable_thinking %}<think>{% endif %}<|image_pad|>{{ tools }}"
        return info
    }

    static var visionResults: [HFModel]
    {
        searchResults.enumerated().map
        { index, model in
            var model = model
            if index % 3 == 0 { model.pipelineTag = "image-text-to-text" }
            return model
        }
    }

    private static var listing: [HFFile]
    {
        let files: [(String, UInt64)] = [
            ("Atlas-35B-Q2_K.gguf", 2_900_000_000), ("Atlas-35B-Q3_K_M.gguf", 4_600_000_000),
            ("Atlas-35B-Q4_K_S.gguf", 6_100_000_000), ("Atlas-35B-Q5_K_M.gguf", 7_600_000_000),
            ("UD-Q4_K_M/Atlas-35B-UD-Q4_K_M-00001-of-00002.gguf", 23_600_000_000),
            ("UD-Q4_K_M/Atlas-35B-UD-Q4_K_M-00002-of-00002.gguf", 11_500_000_000),
            ("UD-Q8_K_XL/Atlas-35B-UD-Q8_K_XL-00001-of-00003.gguf", 40_000_000_000),
            ("UD-Q8_K_XL/Atlas-35B-UD-Q8_K_XL-00002-of-00003.gguf", 40_000_000_000),
            ("UD-Q8_K_XL/Atlas-35B-UD-Q8_K_XL-00003-of-00003.gguf", 12_000_000_000),
            ("mmproj-Atlas-35B-f16.gguf", 900_000_000)
        ]
        let items = files.map { "{\"type\":\"file\",\"path\":\"\($0.0)\",\"size\":135,\"lfs\":{\"size\":\($0.1)}}" }
        return (try? HuggingFace.decodeFiles(Data("[\(items.joined(separator: ","))]".utf8))) ?? []
    }

    static let ENGINE_LOG = [
        "Starting macos-x86_64-vulkan: --model Compass-3B-Q4_K_M.gguf --host 127.0.0.1 --port 52000 --ctx-size 8192 --n-gpu-layers 29 --no-webui --parallel 1 --flash-attn off",
        "sample: loading the model",
        "sample: 29 of 29 layers placed on the graphics card",
        "sample: context of 8192 tokens ready",
        "sample: listening on http://127.0.0.1:52000"
    ]

    static let SERVER_SCRIPT = """
    import json, sys

    TOOLS = [
        {"name": "list_notes", "description": "Lists the names of every note.", "inputSchema": {"type": "object", "properties": {}}},
        {"name": "read_note", "description": "Returns the text of one note.",
         "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}}, "required": ["name"]}},
        {"name": "add_note", "description": "Saves a new note.",
         "inputSchema": {"type": "object", "properties": {"name": {"type": "string"}, "text": {"type": "string"}}, "required": ["name", "text"]}},
    ]

    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        message = json.loads(line)
        if "id" not in message:
            continue
        method = message.get("method")
        if method == "initialize":
            result = {"protocolVersion": message["params"]["protocolVersion"], "capabilities": {"tools": {}},
                      "serverInfo": {"name": "sample-notes", "version": "1"}}
        elif method == "tools/list":
            result = {"tools": TOOLS}
        else:
            result = {"content": [{"type": "text", "text": "This sample server only lists its tools."}]}
        sys.stdout.write(json.dumps({"jsonrpc": "2.0", "id": message["id"], "result": result}) + "\\n")
        sys.stdout.flush()
    """
}

//Writes the start of a GGUF file
struct GGUFWriter
{
    private var body = Data()
    private var count: UInt64 = 0

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data
    {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private mutating func text(_ value: String)
    {
        body.append(GGUFWriter.bytes(UInt64(value.utf8.count)))
        body.append(Data(value.utf8))
    }

    mutating func string(_ key: String, _ value: String)
    {
        text(key)
        body.append(GGUFWriter.bytes(UInt32(8))) //8 means string
        text(value)
        count += 1
    }

    mutating func number(_ key: String, _ value: UInt32)
    {
        text(key)
        body.append(GGUFWriter.bytes(UInt32(4))) //4 means 32-bit whole number
        body.append(GGUFWriter.bytes(value))
        count += 1
    }

    var data: Data
    {
        var data = Data("GGUF".utf8)
        data.append(GGUFWriter.bytes(UInt32(3))) //Format version
        data.append(GGUFWriter.bytes(UInt64(0))) //No tensors
        data.append(GGUFWriter.bytes(count))
        data.append(body)
        return data
    }
}

import Foundation

struct GGUFBuilder
{
    private var body = Data()
    private var count: UInt64 = 0

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data
    {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private mutating func key(_ name: String, type: UInt32)
    {
        body.append(GGUFBuilder.bytes(UInt64(name.utf8.count)))
        body.append(Data(name.utf8))
        body.append(GGUFBuilder.bytes(type))
        count += 1
    }

    mutating func string(_ name: String, _ value: String)
    {
        key(name, type: 8)
        body.append(GGUFBuilder.bytes(UInt64(value.utf8.count)))
        body.append(Data(value.utf8))
    }

    mutating func uint32(_ name: String, _ value: UInt32)
    {
        key(name, type: 4)
        body.append(GGUFBuilder.bytes(value))
    }

    mutating func uint64(_ name: String, _ value: UInt64)
    {
        key(name, type: 10)
        body.append(GGUFBuilder.bytes(value))
    }

    mutating func float32(_ name: String, _ value: Float)
    {
        key(name, type: 6)
        body.append(GGUFBuilder.bytes(value.bitPattern))
    }

    mutating func bool(_ name: String, _ value: Bool)
    {
        key(name, type: 7)
        body.append(value ? 1 : 0)
    }

    mutating func stringArray(_ name: String, _ values: [String])
    {
        key(name, type: 9)
        body.append(GGUFBuilder.bytes(UInt32(8)))
        body.append(GGUFBuilder.bytes(UInt64(values.count)))
        for value in values
        {
            body.append(GGUFBuilder.bytes(UInt64(value.utf8.count)))
            body.append(Data(value.utf8))
        }
    }

    mutating func int32Array(_ name: String, _ values: [Int32])
    {
        key(name, type: 9)
        body.append(GGUFBuilder.bytes(UInt32(5)))
        body.append(GGUFBuilder.bytes(UInt64(values.count)))
        for value in values { body.append(GGUFBuilder.bytes(value)) }
    }

    func data(version: UInt32 = 3, padding: Int = 0) -> Data
    {
        var data = Data("GGUF".utf8)
        data.append(GGUFBuilder.bytes(version))
        data.append(GGUFBuilder.bytes(UInt64(0))) //No tensors
        data.append(GGUFBuilder.bytes(count))
        data.append(body)
        data.append(Data(count: padding)) //Stands in for the weights
        return data
    }
}

func runGGUFTests()
{
    test("GGUF: reads the fields the app uses and skips long lists")
    {
        var builder = GGUFBuilder()
        builder.string("general.architecture", "qwen2")
        builder.string("general.name", "Test Model")
        builder.uint32("general.file_type", 15)
        builder.stringArray("tokenizer.ggml.tokens", (0..<5000).map { "token\($0)" })
        builder.int32Array("tokenizer.ggml.token_type", Array(repeating: 1, count: 5000))
        builder.uint32("qwen2.block_count", 24)
        builder.uint64("qwen2.context_length", 32768)
        builder.uint32("qwen2.embedding_length", 896)
        builder.uint32("qwen2.attention.head_count", 14)
        builder.uint32("qwen2.attention.head_count_kv", 2)
        builder.float32("qwen2.rope.freq_base", 1_000_000)
        builder.bool("general.quantized", true)
        builder.string("tokenizer.chat_template", "{% if tools %}<tool_call>{% endif %}")
        let file = temporaryFolder("gguf").appendingPathComponent("model.gguf")
        try builder.data(padding: 4096).write(to: file)

        let info = try GGUF.read(url: file)
        expectEqual(info.architecture, "qwen2")
        expectEqual(info.name, "Test Model")
        expectEqual(info.blockCount, 24)
        expectEqual(info.offloadableLayers, 25)
        expectEqual(info.contextLength, 32768)
        expectEqual(info.embeddingLength, 896)
        expectEqual(info.headCount, 14)
        expectEqual(info.headCountKV, 2)
        expectEqual(info.fileType, 15)
        expect(info.supportsTools)
        expectEqual(info.metadata["tokenizer.ggml.tokens"], .array(count: 5000))
        expectEqual(info.metadata["general.quantized"], .bool(true))
        expect(info.fileBytes > 4096)
    }

    test("GGUF: a file that is not GGUF is refused")
    {
        let file = temporaryFolder("gguf").appendingPathComponent("fake.gguf")
        try Data("This is not a model file at all".utf8).write(to: file)
        do
        {
            _ = try GGUF.read(url: file)
            expect(false, "should have thrown")
        }
        catch
        {
            expectEqual(error as? GGUFError, .notGGUF)
        }
    }

    test("GGUF: a file cut off in the header reports truncated")
    {
        var builder = GGUFBuilder()
        builder.string("general.architecture", "llama")
        builder.uint32("llama.block_count", 32)
        let whole = builder.data()
        let file = temporaryFolder("gguf").appendingPathComponent("cut.gguf")
        try whole.prefix(whole.count - 3).write(to: file)
        do
        {
            _ = try GGUF.read(url: file)
            expect(false, "should have thrown")
        }
        catch
        {
            expectEqual(error as? GGUFError, .truncated)
        }
    }
}

private func model(gigabytes: Double, layers: Int = 32, trainedContext: Int = 32768) -> GGUFInfo
{
    var info = GGUFInfo()
    info.fileBytes = UInt64(gigabytes * 1024 * 1024 * 1024)
    info.architecture = "llama"
    info.blockCount = layers
    info.contextLength = trainedContext
    info.embeddingLength = 4096
    info.headCount = 32
    info.headCountKV = 8
    return info
}

func runFitTests()
{
    let GB: UInt64 = 1024 * 1024 * 1024
    let intelMac = MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GB)
    let appleSilicon = MemoryBudget.unifiedMemory(ramBytes: 24 * GB)

    test("Fit: the key/value cache size follows the model's shape")
    {
        //32 layers x 8 heads x (128 + 128) x 2 bytes = 131072 bytes a token
        expectEqual(FitCalculator.contextBytesPerToken(model(gigabytes: 4)), 131072)
    }

    test("Fit: graphics memory keeps some back for the screen")
    {
        expect(intelMac.gpuBytes < 8192 * 1024 * 1024)
        expect(intelMac.gpuBytes >= 7 * GB)
    }

    test("Fit: a 4 GB model fits on an 8 GB card with every layer on it")
    {
        let plan = FitCalculator.plan(info: model(gigabytes: 4.1), budget: intelMac)
        expectEqual(plan.verdict, .fitsOnGPU)
        expectEqual(plan.gpuLayers, 33)
        expectEqual(plan.contextLength, 8192)
        expect(plan.gpuBytes <= intelMac.gpuBytes)
    }

    test("Fit: the default is never the model's full context window")
    {
        let plan = FitCalculator.plan(info: model(gigabytes: 2, trainedContext: 131072), budget: intelMac)
        expectEqual(plan.contextLength, 8192, "a 131072 window is not used just because it exists")
        let small = FitCalculator.plan(info: model(gigabytes: 2, trainedContext: 4096), budget: intelMac)
        expectEqual(small.contextLength, 4096, "but never more than the model was trained with")
    }

    test("Fit: context shrinks before layers leave the graphics card")
    {
        //6.3 GB of weights leaves room for 2048 tokens of context but not 4096
        let plan = FitCalculator.plan(info: model(gigabytes: 6.3), budget: intelMac)
        expectEqual(plan.verdict, .fitsOnGPU)
        expectEqual(plan.gpuLayers, 33)
        expectEqual(plan.contextLength, 2048)
        expect(plan.gpuBytes <= intelMac.gpuBytes)
        expect(plan.notes.contains { $0.contains("Context reduced") })
    }

    test("Fit: a model bigger than the card runs partly on the processor, within the card's limit")
    {
        let plan = FitCalculator.plan(info: model(gigabytes: 12), budget: intelMac)
        expectEqual(plan.verdict, .partlyOnCPU)
        expect(plan.gpuLayers > 0 && plan.gpuLayers < 33)
        expect(plan.gpuBytes <= intelMac.gpuBytes, "never asks the card for more than it has")
    }

    test("Fit: a model bigger than the whole Mac is too big")
    {
        let plan = FitCalculator.plan(info: model(gigabytes: 80), budget: intelMac)
        expectEqual(plan.verdict, .tooBig)
    }

    test("Fit: a manual choice that overflows the card is flagged before loading")
    {
        let estimate = FitCalculator.estimate(info: model(gigabytes: 6.5), contextLength: 32768, gpuLayers: 33, budget: intelMac)
        expectEqual(estimate.verdict, .tooBig)
        expect(estimate.notes.contains { $0.contains("very slow") })
    }

    test("Fit: asking for more context than the model was trained with gives a note")
    {
        let estimate = FitCalculator.estimate(info: model(gigabytes: 1, trainedContext: 4096), contextLength: 8192, gpuLayers: 33, budget: intelMac)
        expect(estimate.notes.contains { $0.contains("trained with") })
    }

    test("Fit: Apple silicon budgets from the Mac's shared memory")
    {
        expectEqual(FitCalculator.plan(info: model(gigabytes: 9), budget: appleSilicon).verdict, .fitsOnGPU)
        expectEqual(FitCalculator.plan(info: model(gigabytes: 30), budget: appleSilicon).verdict, .tooBig)
    }

    test("Fit: the quick answer from file size alone")
    {
        expectEqual(FitCalculator.quickVerdict(fileBytes: 4 * GB, budget: intelMac), .fitsOnGPU)
        expectEqual(FitCalculator.quickVerdict(fileBytes: 12 * GB, budget: intelMac), .partlyOnCPU)
        expectEqual(FitCalculator.quickVerdict(fileBytes: 60 * GB, budget: intelMac), .tooBig)
        expectEqual(FitCalculator.quickVerdict(fileBytes: 20 * GB, budget: appleSilicon), .tooBig)
    }
}

func runEngineTests()
{
    func makeEngine(in root: URL, id: String, arch: String, backend: String, extra: String = "") throws
    {
        let folder = root.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let server = folder.appendingPathComponent("bin/llama-server")
        try Data("#!/bin/sh\n".utf8).write(to: server)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: server.path)
        let json = "{\"id\":\"\(id)\",\"arch\":\"\(arch)\",\"backend\":\"\(backend)\",\"llamaCppVersion\":\"b1\",\"server\":\"bin/llama-server\"\(extra)}"
        try Data(json.utf8).write(to: folder.appendingPathComponent("engine.json"))
    }

    test("Engine: the manifest is read and ${ENGINE_DIR} is filled in")
    {
        let root = temporaryFolder("engines")
        let extra = ",\"env\":{\"VK_ICD_FILENAMES\":\"${ENGINE_DIR}/lib/icd.json\"},\"defaultArgs\":[\"--flash-attn\",\"off\",\"--threads\",\"8\"],\"gpu\":{\"vramMB\":8192},\"notes\":\"test\""
        try makeEngine(in: root, id: "macos-x86_64-vulkan", arch: "x86_64", backend: "vulkan", extra: extra)
        let engines = EngineCatalogue.discover(in: [root])
        expectEqual(engines.count, 1)
        let engine = engines[0]
        expectEqual(engine.environment["VK_ICD_FILENAMES"], root.appendingPathComponent("macos-x86_64-vulkan").path + "/lib/icd.json")
        expectEqual(engine.serverURL.path, root.appendingPathComponent("macos-x86_64-vulkan/bin/llama-server").path)
        expect(engine.locksFlashAttention)
        let budget = engine.budget(ramBytes: 64 * 1024 * 1024 * 1024)
        expect(!budget.unified)
        expect(budget.gpuBytes < 8192 * 1024 * 1024)
    }

    test("Engine: the one matching this Mac's processor is chosen")
    {
        let root = temporaryFolder("engines")
        try makeEngine(in: root, id: "a-cpu", arch: "x86_64", backend: "cpu")
        try makeEngine(in: root, id: "b-vulkan", arch: "x86_64", backend: "vulkan")
        try makeEngine(in: root, id: "c-metal", arch: "arm64", backend: "metal")
        let engines = EngineCatalogue.discover(in: [root])
        expectEqual(EngineCatalogue.choose(from: engines, arch: "x86_64")?.id, "b-vulkan", "a graphics engine beats a processor-only one")
        expectEqual(EngineCatalogue.choose(from: engines, arch: "arm64")?.id, "c-metal")
        expectEqual(EngineCatalogue.choose(from: engines, preferredID: "a-cpu", arch: "x86_64")?.id, "a-cpu")
    }

    test("Engine: no engine, a broken manifest or a missing server is handled without a crash")
    {
        let root = temporaryFolder("engines")
        expect(EngineCatalogue.choose(from: EngineCatalogue.discover(in: [root]), arch: "arm64") == nil)
        let broken = root.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: broken.appendingPathComponent("engine.json"))
        let ghost = root.appendingPathComponent("ghost")
        try FileManager.default.createDirectory(at: ghost, withIntermediateDirectories: true)
        try Data("{\"id\":\"ghost\",\"arch\":\"arm64\",\"backend\":\"metal\",\"server\":\"bin/llama-server\"}".utf8)
            .write(to: ghost.appendingPathComponent("engine.json"))
        let engines = EngineCatalogue.discover(in: [root, root.appendingPathComponent("does-not-exist")])
        expectEqual(engines.map { $0.id }, ["ghost"])
        expect(EngineCatalogue.choose(from: engines, arch: "arm64") == nil, "its server file does not exist")
    }

    test("Engine: arguments respect an engine that turns flash attention off")
    {
        let manifest = EngineManifest(id: "v", arch: "x86_64", backend: "vulkan", llamaCppVersion: nil, server: "bin/llama-server",
                                      env: nil, defaultArgs: ["-fa", "off", "--threads", "8", "-c", "999999", "-ngl", "99"], gpu: nil, notes: nil)
        let engine = Engine(manifest: manifest, folder: URL(fileURLWithPath: "/tmp/engine"))
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 5000, contextLength: 4096, gpuLayers: 20)
        options.flashAttention = true //The engine's setting must win over this
        let args = EngineArguments.build(engine: engine, options: options)
        expectEqual(args, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "5000", "--ctx-size", "4096",
                           "--n-gpu-layers", "20", "--no-webui", "--jinja", "--no-context-shift", "--parallel", "1", "-lv", "4", "-fa", "off", "--threads", "8"])
    }

    test("Engine: one slot unless the engine asks for more")
    {
        func arguments(_ extra: [String]) -> [String]
        {
            let manifest = EngineManifest(id: "m", arch: "arm64", backend: "metal", llamaCppVersion: nil, server: "s",
                                          env: nil, defaultArgs: extra, gpu: nil, notes: nil)
            let options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 2048, gpuLayers: 0)
            return EngineArguments.build(engine: Engine(manifest: manifest, folder: URL(fileURLWithPath: "/tmp")), options: options)
        }
        let plain = arguments([])
        expectEqual(plain.firstIndex(of: "--parallel").map { plain[$0 + 1] }, "1")
        expect(arguments(["-np", "4"]).suffix(2) == ["-np", "4"])
        expect(!arguments(["-np", "4"]).contains("--parallel"))
    }

    test("Engine: flash attention defaults off for Vulkan and on for Metal")
    {
        func engine(_ backend: String) -> Engine
        {
            Engine(manifest: EngineManifest(id: backend, arch: "arm64", backend: backend, llamaCppVersion: nil, server: "s",
                                            env: nil, defaultArgs: nil, gpu: nil, notes: nil), folder: URL(fileURLWithPath: "/tmp"))
        }
        func arguments(_ backend: String, choice: Bool? = nil) -> [String]
        {
            var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 2048, gpuLayers: 0)
            options.flashAttention = EngineArguments.flashAttentionArgument(engine: engine(backend), choice: choice)
            return EngineArguments.build(engine: engine(backend), options: options)
        }
        let vulkan = arguments("vulkan")
        expectEqual(vulkan.firstIndex(of: "--flash-attn").map { vulkan[$0 + 1] }, "off")
        expect(!engine("vulkan").flashAttentionDefault)
        //llama.cpp turns it on by itself for Metal, so nothing is passed
        expect(!arguments("metal").contains("--flash-attn"))
        expect(engine("metal").flashAttentionDefault)
        let chosen = arguments("metal", choice: false)
        expectEqual(chosen.firstIndex(of: "--flash-attn").map { chosen[$0 + 1] }, "off")
    }

    test("Engine: the server's /props reply gives the context really in use")
    {
        let props = EngineProps.decode(Data("{\"default_generation_settings\":{\"n_ctx\":4096},\"total_slots\":1,\"model_path\":\"/m.gguf\"}".utf8))
        expectEqual(props?.contextLength, 4096)
        expectEqual(props?.slots, 1)
    }
}

func runHuggingFaceTests()
{
    test("Hugging Face: search results decode, including gated repositories")
    {
        let json = """
        [{"_id":"1","id":"bartowski/Qwen2.5-1.5B-Instruct-GGUF","likes":12,"private":false,"downloads":54321,
          "tags":["gguf","text-generation"],"pipeline_tag":"text-generation","modelId":"bartowski/Qwen2.5-1.5B-Instruct-GGUF"},
         {"modelId":"someone/gated-model-GGUF","gated":"auto"},
         {"id":"other/open-GGUF","gated":false,"downloads":3}]
        """
        let models = try HuggingFace.decodeSearch(Data(json.utf8))
        expectEqual(models.count, 3)
        expectEqual(models[0].publisher, "bartowski")
        expectEqual(models[0].repository, "Qwen2.5-1.5B-Instruct-GGUF")
        expectEqual(models[0].downloads, 54321)
        expectEqual(models[0].gated, false)
        expectEqual(models[1].id, "someone/gated-model-GGUF")
        expectEqual(models[1].gated, true)
        expectEqual(models[2].gated, false)
    }

    test("Hugging Face: file lists use the LFS size and group split files")
    {
        let json = """
        [{"type":"file","oid":"a","size":1519,"path":".gitattributes"},
         {"type":"directory","oid":"b","size":0,"path":"extra"},
         {"type":"file","oid":"c","size":135,"lfs":{"oid":"x","size":1117320736,"pointerSize":135},"path":"model-Q4_K_M.gguf"},
         {"type":"file","oid":"d","size":135,"lfs":{"oid":"y","size":986048768,"pointerSize":135},"path":"model-Q3_K_L.gguf"},
         {"type":"file","oid":"e","size":135,"lfs":{"oid":"z","size":4000000000,"pointerSize":135},"path":"big-Q8_0-00001-of-00002.gguf"},
         {"type":"file","oid":"f","size":135,"lfs":{"oid":"w","size":3000000000,"pointerSize":135},"path":"big-Q8_0-00002-of-00002.gguf"},
         {"type":"file","oid":"g","size":135,"lfs":{"oid":"v","size":600000000,"pointerSize":135},"path":"mmproj-model-f16.gguf"}]
        """
        let files = try HuggingFace.decodeFiles(Data(json.utf8))
        expectEqual(files.count, 6, "the directory entry is left out")
        let models = HuggingFace.modelFiles(from: files)
        expectEqual(models.map { $0.name }, ["model-Q3_K_L.gguf", "model-Q4_K_M.gguf", "big-Q8_0.gguf"], "smallest first, projector left out")
        expectEqual(models[1].size, 1117320736)
        expectEqual(models[2].size, 7000000000)
        expectEqual(models[2].parts.count, 2)
        expectEqual(models[2].quantisation, "Q8_0")
    }

    test("Hugging Face: same-named files in different folders stay separate")
    {
        let files = [HFFile(path: "small/model-Q8_0.gguf", size: 100), HFFile(path: "large/model-Q8_0.gguf", size: 200),
                     HFFile(path: "model-Q8_0.gguf", size: 300)]
        let models = HuggingFace.modelFiles(from: files)
        expectEqual(models.map { $0.id }, ["small/model-Q8_0.gguf", "large/model-Q8_0.gguf", "model-Q8_0.gguf"])
        expectEqual(Set(models.map { $0.id }).count, 3, "every row has its own id")
        expectEqual(models[0].localRepo("pub/repo"), "pub/repo/small")
        expectEqual(models[2].localRepo("pub/repo"), "pub/repo")
        let library = ModelLibrary(folder: URL(fileURLWithPath: "/tmp/models"))
        expectEqual(library.destination(repo: "pub/../../etc", fileName: "../x.gguf").path, "/tmp/models/pub/etc/x.gguf", "no escaping the models folder")
    }

    test("Model library: a split model is listed once with the size of all its parts")
    {
        let folder = temporaryFolder("split")
        let library = ModelLibrary(folder: folder)
        let first = library.destination(repo: "pub/big", fileName: "big-Q4_K_M-00001-of-00002.gguf")
        let second = library.destination(repo: "pub/big", fileName: "big-Q4_K_M-00002-of-00002.gguf")
        try FileManager.default.createDirectory(at: first.deletingLastPathComponent(), withIntermediateDirectories: true)
        var builder = GGUFBuilder()
        builder.string("general.architecture", "llama")
        builder.uint32("llama.block_count", 4)
        try builder.data().write(to: first)
        try Data(repeating: 0, count: 5000).write(to: second)
        let models = library.scan()
        expectEqual(models.count, 1)
        let firstSize = UInt64(try Data(contentsOf: first).count)
        expectEqual(models.first?.sizeBytes, firstSize + 5000)
        expectEqual(models.first?.info?.fileBytes, firstSize + 5000)
        try library.delete(models[0])
        expect(!FileManager.default.fileExists(atPath: second.path), "deleting removes every part")
    }

    test("Hugging Face: quantisation names are picked out of file names")
    {
        expectEqual(HuggingFace.quantisation(of: "Qwen2.5-7B-Instruct-Q4_K_M.gguf"), "Q4_K_M")
        expectEqual(HuggingFace.quantisation(of: "llama-3.2-3b-instruct-q8_0.gguf"), "Q8_0")
        expectEqual(HuggingFace.quantisation(of: "model.IQ4_XS.gguf"), "IQ4_XS")
        expectEqual(HuggingFace.quantisation(of: "model-f16.gguf"), "F16")
        expectEqual(HuggingFace.quantisation(of: "model-Q5_K_S-00001-of-00003.gguf"), "Q5_K_S")
        expectEqual(HuggingFace.quantisation(of: "Qwen3-1.7B-UD-Q4_K_XL.gguf"), "Q4_K_XL")
        expectEqual(HuggingFace.quantisation(of: "Qwen3-1.7B-BF16.gguf"), "BF16")
        expectEqual(HuggingFace.quantisation(of: "plain-name.gguf"), "")
    }

    test("Hugging Face: URLs are built for search, file lists and downloads")
    {
        let search = HuggingFace.searchURL("qwen 2.5").absoluteString
        expect(search.contains("search=qwen%202.5") && search.contains("filter=gguf"), search)
        expectEqual(HuggingFace.filesURL(repo: "a/b").absoluteString, "https://huggingface.co/api/models/a/b/tree/main?recursive=true")
        expectEqual(HuggingFace.downloadURL(repo: "a/b", path: "sub dir/m.gguf").absoluteString,
                    "https://huggingface.co/a/b/resolve/main/sub%20dir/m.gguf?download=true")
    }
}

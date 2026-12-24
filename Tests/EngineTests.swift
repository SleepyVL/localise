import Foundation

private let MIB: UInt64 = 1024 * 1024
private let GIB: UInt64 = 1024 * 1024 * 1024

private struct ModelFileBuilder
{
    private var pairs = Data()
    private var pairCount: UInt64 = 0
    var tensors: [(name: String, shape: [UInt64], type: UInt32)] = []

    private static func bytes<T: FixedWidthInteger>(_ value: T) -> Data
    {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func text(_ value: String) -> Data
    {
        bytes(UInt64(value.utf8.count)) + Data(value.utf8)
    }

    mutating func string(_ key: String, _ value: String)
    {
        pairs.append(ModelFileBuilder.text(key) + ModelFileBuilder.bytes(UInt32(8)) + ModelFileBuilder.text(value))
        pairCount += 1
    }

    mutating func uint32(_ key: String, _ value: UInt32)
    {
        pairs.append(ModelFileBuilder.text(key) + ModelFileBuilder.bytes(UInt32(4)) + ModelFileBuilder.bytes(value))
        pairCount += 1
    }

    mutating func raw(_ key: String, type: UInt32, _ payload: Data)
    {
        pairs.append(ModelFileBuilder.text(key) + ModelFileBuilder.bytes(type) + payload)
        pairCount += 1
    }

    //Type 0 is 32-bit floats (4 bytes a number), type 1 is 16-bit (2 bytes)
    mutating func tensor(_ name: String, shape: [UInt64], type: UInt32 = 0)
    {
        tensors.append((name, shape, type))
    }

    //dropFromEnd cuts bytes off the weights, like an unfinished download
    func data(dropFromEnd: Int = 0) -> Data
    {
        var header = Data("GGUF".utf8)
        header.append(ModelFileBuilder.bytes(UInt32(3)))
        header.append(ModelFileBuilder.bytes(UInt64(tensors.count)))
        header.append(ModelFileBuilder.bytes(pairCount))
        header.append(pairs)
        var offset: UInt64 = 0
        for tensor in tensors
        {
            header.append(ModelFileBuilder.text(tensor.name))
            header.append(ModelFileBuilder.bytes(UInt32(tensor.shape.count)))
            for size in tensor.shape { header.append(ModelFileBuilder.bytes(size)) }
            header.append(ModelFileBuilder.bytes(tensor.type))
            header.append(ModelFileBuilder.bytes(offset))
            let bytes = tensor.shape.reduce(1, *) * (tensor.type == 1 ? 2 : 4)
            offset += (bytes + 31) / 32 * 32
        }
        let padded = (header.count + 31) / 32 * 32
        header.append(Data(count: padded - header.count))
        header.append(Data(count: Int(offset)))
        return dropFromEnd > 0 ? header.prefix(header.count - dropFromEnd) : header
    }

    static func smallExpertModel() -> ModelFileBuilder
    {
        var builder = ModelFileBuilder()
        builder.string("general.architecture", "qwen4exp")
        builder.uint32("qwen4exp.block_count", 4)
        builder.uint32("qwen4exp.context_length", 32768)
        builder.uint32("qwen4exp.embedding_length", 64)
        builder.uint32("qwen4exp.attention.head_count", 4)
        builder.uint32("qwen4exp.attention.head_count_kv", 2)
        builder.uint32("qwen4exp.expert_count", 16)
        builder.uint32("qwen4exp.expert_used_count", 2)
        builder.tensor("token_embd.weight", shape: [64, 100])
        for block in 0..<4
        {
            builder.tensor("blk.\(block).attn_q.weight", shape: [64, 64])
            builder.tensor("blk.\(block).ffn_gate_inp.weight", shape: [64, 16])
            builder.tensor("blk.\(block).ffn_up_exps.weight", shape: [64, 128, 16])
            builder.tensor("blk.\(block).ffn_down_exps.weight", shape: [128, 64, 16])
            builder.tensor("blk.\(block).ffn_gate_exps.weight", shape: [64, 128, 16])
        }
        builder.tensor("output_norm.weight", shape: [64])
        builder.tensor("output.weight", shape: [64, 100], type: 1)
        return builder
    }
}

//Models with the sizes llama.cpp reported on the Intel Mac
private func denseModel(fileMiB: UInt64, inputMiB: UInt64, layers: Int, embedding: Int, heads: Int, headsKV: Int) -> GGUFInfo
{
    var info = GGUFInfo()
    info.architecture = "llama"
    info.blockCount = layers
    info.contextLength = 131072
    info.embeddingLength = embedding
    info.headCount = heads
    info.headCountKV = headsKV
    info.fileBytes = fileMiB * MIB
    var layout = GGUFLayout()
    let each = (fileMiB - inputMiB) * MIB / UInt64(layers + 1)
    layout.blockBytes = Array(repeating: each, count: layers)
    layout.expertBytes = Array(repeating: 0, count: layers)
    layout.inputBytes = inputMiB * MIB
    layout.outputBytes = (fileMiB - inputMiB) * MIB - each * UInt64(layers)
    layout.tensorCount = 1
    info.layout = layout
    return info
}

private let llama3B = denseModel(fileMiB: 1926, inputMiB: 8, layers: 28, embedding: 3072, heads: 24, headsKV: 8)
private let llama8B = denseModel(fileMiB: 4693, inputMiB: 290, layers: 32, embedding: 4096, heads: 32, headsKV: 8)

func expertModel() -> GGUFInfo
{
    var info = GGUFInfo()
    info.architecture = "qwen4exp"
    info.blockCount = 40
    info.contextLength = 1_048_576
    info.embeddingLength = 2048
    info.headCount = 16
    info.headCountKV = 2
    info.keyLength = 128
    info.valueLength = 128
    info.expertCount = 256
    info.expertUsedCount = 8
    info.partCount = 2
    info.fileBytes = 33_546 * MIB
    var layout = GGUFLayout()
    let shared = 46 * MIB //Attention and the router, in every layer
    let experts = (33_546 - 2441 - 600) * MIB / 40
    layout.blockBytes = Array(repeating: shared + experts, count: 40)
    layout.expertBytes = Array(repeating: experts, count: 40)
    layout.inputBytes = 600 * MIB
    layout.outputBytes = 2441 * MIB - shared * 40
    layout.tensorCount = 1
    info.layout = layout
    info.fileBytes = layout.totalBytes
    return info
}

private func intelBudget() -> MemoryBudget
{
    var budget = MemoryBudget.discrete(vramMB: 8176, ramBytes: 64 * GIB)
    budget.gpuBytes = 7150 * MIB
    budget.workingRule = .measuredVulkan
    return budget
}

private func mib(_ bytes: UInt64) -> Int
{
    Int(bytes / MIB)
}

private func engine(backend: String = "metal", defaultArgs: [String]? = nil, change: (inout EngineManifest) -> Void = { _ in }) -> Engine
{
    var manifest = EngineManifest(id: backend, arch: "arm64", backend: backend, server: "bin/llama-server")
    manifest.defaultArgs = defaultArgs
    change(&manifest)
    return Engine(manifest: manifest, folder: URL(fileURLWithPath: "/tmp/engine"))
}

private func intelEngine() throws -> Engine
{
    let file = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-x86_64-vulkan/engine.json")
    let manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: file))
    return Engine(manifest: manifest, folder: file.deletingLastPathComponent())
}

//A tiered layering run by the main engine, SecondEngineTests covers the second one
private func intelWithOwnTier() throws -> Engine
{
    var engine = try intelEngine()
    var layouts = engine.manifest.architectures?.value?["qwen4exp"]?.value?.layouts?.value ?? []
    guard let index = layouts.firstIndex(where: { $0.value?.id == "tiered" }) else { return engine }
    layouts[index].value?.engine = nil
    layouts[index].value?.name = "Tiered"
    layouts[index].value?.args = ["--gpu-layers", "99", "--moe-cache-mib", "${TIER_MB}", "--moe-cache-cpu-share", "0.95"]
    engine.manifest.architectures?.value?["qwen4exp"]?.value?.layouts = Lenient(layouts)
    return engine
}

//A shell script standing in for llama-server
private func scriptEngine(_ folder: URL, script: String) throws -> Engine
{
    let file = folder.appendingPathComponent("server.sh")
    try ("#!/bin/sh\n" + script + "\n").write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    let manifest = EngineManifest(id: "script", arch: EngineCatalogue.currentArch, backend: "cpu", server: "server.sh")
    return Engine(manifest: manifest, folder: folder)
}

//A running process that is not this app
private func sleeper(_ seconds: Int = 30) throws -> Process
{
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sleep")
    process.arguments = [String(seconds)]
    try process.run()
    return process
}

func runEngineLaneTests() async
{
    test("GGUF: the tensor table gives each layer's weights and picks out the experts")
    {
        let file = temporaryFolder("layout").appendingPathComponent("moe.gguf")
        try ModelFileBuilder.smallExpertModel().data().write(to: file)
        let info = try GGUF.read(url: file)
        expect(info.isMixtureOfExperts)
        expectEqual(info.expertCount, 16)
        expectEqual(info.expertUsedCount, 2)
        guard let layout = info.layout else { expect(false, "no layout"); return }
        expectEqual(layout.blockBytes.count, 4)
        //Each layer: attention 64x64x4, router 64x16x4, three expert tensors of 64x128x16x4
        let experts: UInt64 = 3 * 64 * 128 * 16 * 4
        let shared: UInt64 = 64 * 64 * 4 + 64 * 16 * 4
        let input: UInt64 = 64 * 100 * 4
        let output: UInt64 = 64 * 4 + 64 * 100 * 2
        expectEqual(layout.expertBytes, [experts, experts, experts, experts])
        expectEqual(layout.blockBytes, [experts + shared, experts + shared, experts + shared, experts + shared])
        expectEqual(layout.inputBytes, input)
        expectEqual(layout.outputBytes, output)
        expectEqual(info.shortBy, 0)
        expect(info.loadBlocker == nil)
        expect(GGUFLayout.isExpertTensor("ffn_gate_up_exps") && GGUFLayout.isExpertTensor("ffn_down_chexps"))
        expect(!GGUFLayout.isExpertTensor("ffn_norm_exps") && !GGUFLayout.isExpertTensor("ffn_gate_inp") && !GGUFLayout.isExpertTensor("ffn_up"))
    }

    test("GGUF: the table of word pieces for every layer stays off the card, and a tied model's second embedding is on it")
    {
        var layout = GGUFLayout()
        layout.add(name: "token_embd.weight", bytes: 300)
        layout.add(name: "per_layer_token_embd.weight", bytes: 11_000)
        layout.add(name: "output_norm.weight", bytes: 5)
        layout.add(name: "blk.0.attn_q.weight", bytes: 40)
        expectEqual(layout.inputBytes, 300)
        expectEqual(layout.perLayerTableBytes, 11_000)
        expectEqual(layout.outputBytes, 5)
        expectEqual(layout.totalBytes, 11_345)
        expect(!layout.hasOutputTensor)
        layout.add(name: "output.weight", bytes: 500)
        expect(layout.hasOutputTensor)
        expectEqual(layout.outputBytes, 505)

        for tied in [true, false]
        {
            var builder = ModelFileBuilder.smallExpertModel()
            if tied { builder.tensors.removeAll { $0.name == "output.weight" } }
            let file = temporaryFolder("tied-\(tied)").appendingPathComponent("m.gguf")
            try builder.data().write(to: file)
            let output: UInt64 = tied ? 64 * 4 + 64 * 100 * 4 : 64 * 4 + 64 * 100 * 2
            expectEqual(try GGUF.read(url: file).layout?.outputBytes, output, tied ? "a copy of the embedding" : "its own")
        }
    }

    test("GGUF: a file cut short in its weights is caught before the engine is started")
    {
        let file = temporaryFolder("cut").appendingPathComponent("cut.gguf")
        try ModelFileBuilder.smallExpertModel().data(dropFromEnd: 5000).write(to: file)
        let info = try GGUF.read(url: file)
        expectEqual(info.shortBy, 5000)
        expect(info.loadBlocker?.contains("cut short") == true, info.loadBlocker ?? "nil")
    }

    test("GGUF: a split model adds up every part, and a missing part is named")
    {
        let folder = temporaryFolder("parts")
        var first = ModelFileBuilder()
        first.string("general.architecture", "llama")
        first.uint32("llama.block_count", 2)
        first.tensor("token_embd.weight", shape: [8, 50])
        first.tensor("blk.0.attn_q.weight", shape: [8, 8])
        var second = ModelFileBuilder()
        second.tensor("blk.1.attn_q.weight", shape: [16, 16])
        second.tensor("output.weight", shape: [8, 50])
        let firstFile = folder.appendingPathComponent("big-Q4_K_M-00001-of-00002.gguf")
        let secondFile = folder.appendingPathComponent("big-Q4_K_M-00002-of-00002.gguf")
        try first.data().write(to: firstFile)
        try second.data().write(to: secondFile)

        let whole = try GGUF.read(url: firstFile)
        expectEqual(whole.partCount, 2)
        expectEqual(whole.fileBytes, UInt64(try Data(contentsOf: firstFile).count + (try Data(contentsOf: secondFile).count)))
        expectEqual(whole.layout?.blockBytes, [8 * 8 * 4, 16 * 16 * 4], "the second part's tensors are counted")
        expectEqual(whole.layout?.outputBytes, 8 * 50 * 4)
        expect(whole.missingParts.isEmpty && whole.loadBlocker == nil)

        try FileManager.default.removeItem(at: secondFile)
        let partial = try GGUF.read(url: firstFile)
        expectEqual(partial.missingParts, ["big-Q4_K_M-00002-of-00002.gguf"])
        expect(partial.loadBlocker?.contains("big-Q4_K_M-00002-of-00002.gguf") == true)

        try Data("<html>Not found</html>".utf8).write(to: secondFile)
        let junk = try GGUF.read(url: firstFile)
        expect(junk.loadBlocker?.contains("big-Q4_K_M-00002-of-00002.gguf is not a readable part") == true, junk.loadBlocker ?? "nil")
        expectEqual(junk.shortBy, 0, "no made-up count of missing bytes")
    }

    test("GGUF: a model reached through a link is measured as the real file")
    {
        let folder = temporaryFolder("link")
        let real = folder.appendingPathComponent("elsewhere.gguf")
        try ModelFileBuilder.smallExpertModel().data().write(to: real)
        let link = folder.appendingPathComponent("linked.gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let direct = try GGUF.read(url: real)
        let viaLink = try GGUF.read(url: link)
        expectEqual(viaLink.fileBytes, direct.fileBytes)
        expect(viaLink.fileBytes > 100_000)
        //The planner must count the tensors even if a link's size overwrites fileBytes
        var fooled = viaLink
        fooled.fileBytes = 112
        expect(fooled.weightBytes > 100_000)
    }

    test("GGUF: damaged counts, lengths and numbers give an error, never a crash")
    {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let folder = temporaryFolder("damage")
        func read(_ builder: ModelFileBuilder, _ name: String) -> Result<GGUFInfo, Error>
        {
            let file = folder.appendingPathComponent(name)
            try? builder.data().write(to: file)
            return Result { try GGUF.read(url: file) }
        }
        func plain() -> ModelFileBuilder
        {
            var builder = ModelFileBuilder()
            builder.string("general.architecture", "llama")
            builder.uint32("llama.block_count", 32)
            return builder
        }

        //A list whose count times its item size does not fit in 64 bits
        var overflow = plain()
        overflow.raw("tokenizer.ggml.scores", type: 9, bytes(UInt32(10)) + bytes(UInt64(0x4000_0000_0000_0000)))
        if case .failure(let error) = read(overflow, "overflow.gguf") { expectEqual(error as? GGUFError, .truncated) }
        else { expect(false, "a list longer than the file was accepted") }

        //More strings than the file has bytes
        var strings = plain()
        strings.raw("tokenizer.ggml.tokens", type: 9, bytes(UInt32(8)) + bytes(UInt64.max))
        if case .success = read(strings, "strings.gguf") { expect(false, "a string list longer than the file was accepted") }

        //Not-a-number where a whole number belongs
        var nan = plain()
        nan.raw("general.file_type", type: 6, bytes(Float.nan.bitPattern))
        nan.raw("llama.context_length", type: 12, bytes(Double.infinity.bitPattern))
        if case .success(let info) = read(nan, "nan.gguf")
        {
            expect(info.fileType == nil)
            expectEqual(info.contextLength, 0)
        }
        else { expect(false, "a header with not-a-number in it should still read") }

        var nested = plain()
        nested.raw("general.nested", type: 9, bytes(UInt32(9)) + bytes(UInt64(2))
                   + bytes(UInt32(4)) + bytes(UInt64(1)) + bytes(UInt32(7))
                   + bytes(UInt32(4)) + bytes(UInt64(2)) + bytes(UInt32(8)) + bytes(UInt32(9)))
        nested.uint32("llama.context_length", 4096)
        if case .success(let info) = read(nested, "nested.gguf") { expectEqual(info.contextLength, 4096) }
        else { expect(false, "a list of lists should be stepped over") }

        var data = Data("GGUF".utf8) + bytes(UInt32(3)) + bytes(UInt64.max) + bytes(UInt64.max)
        data.append(Data(count: 64))
        let counts = folder.appendingPathComponent("counts.gguf")
        try data.write(to: counts)
        expect((try? GGUF.read(url: counts)) == nil)
        var absurd = plain()
        absurd.uint32("llama.attention.head_count", UInt32.max)
        if case .success(let info) = read(absurd, "absurd.gguf")
        {
            expect(info.headCount <= 65536)
            _ = FitCalculator.plan(info: info, budget: .discrete(vramMB: 8192, ramBytes: 64 * GIB)) //Must not trap
        }

        //A tensor whose shape overflows
        var tensorFile = Data("GGUF".utf8) + bytes(UInt32(3)) + bytes(UInt64(1)) + bytes(UInt64(0))
        tensorFile.append(bytes(UInt64(1)) + Data("t".utf8) + bytes(UInt32(2)) + bytes(UInt64.max) + bytes(UInt64.max) + bytes(UInt32(0)) + bytes(UInt64(0)))
        let tensorPath = folder.appendingPathComponent("tensor.gguf")
        try tensorFile.write(to: tensorPath)
        expect((try? GGUF.read(url: tensorPath)) == nil)
    }

    test("Plan: the working memory rule matches what the Intel Mac's engine reported")
    {
        //Measured with flash attention off, in MiB: weights + cache + working memory
        let eight = FitCalculator.estimate(info: llama8B, contextLength: 8192, gpuLayers: 33, budget: intelBudget(), flashAttention: false)
        expectEqual(mib(eight.gpuContextBytes), 1024)
        expect(abs(mib(eight.gpuWorkingBytes) - 564) <= 12, "working \(mib(eight.gpuWorkingBytes))")
        expect(abs(mib(eight.gpuBytes) - 5991) <= 16, "8B total \(mib(eight.gpuBytes))")
        let over = FitCalculator.estimate(info: llama8B, contextLength: 16384, gpuLayers: 33, budget: intelBudget(), flashAttention: false)
        expect(abs(mib(over.gpuBytes) - 8571) <= 16, "8B at 16,384 total \(mib(over.gpuBytes))")
        expectEqual(over.verdict, .tooBig)
        let three = FitCalculator.estimate(info: llama3B, contextLength: 8192, gpuLayers: 29, budget: intelBudget(), flashAttention: false)
        expect(abs(mib(three.gpuBytes) - 3242) <= 16, "3B total \(mib(three.gpuBytes))")
        expectEqual(FitCalculator.estimate(info: llama3B, contextLength: 24576, gpuLayers: 29, budget: intelBudget(), flashAttention: false).verdict, .fitsOnGPU)
        expectEqual(FitCalculator.estimate(info: llama3B, contextLength: 28672, gpuLayers: 29, budget: intelBudget(), flashAttention: false).verdict, .tooBig)
        expectEqual(FitCalculator.estimate(info: llama8B, contextLength: 15360, gpuLayers: 33, budget: intelBudget(), flashAttention: false).verdict, .tooBig)
    }

    test("Plan: the working memory rule matches what this Mac's Metal engine reported")
    {
        //Measured on a 1.7B model, flash attention makes the working memory much smaller
        var info = GGUFInfo()
        info.headCount = 16
        let base = FitNumbers.WORKING_BASE_BYTES
        func extra(_ context: Int, _ flash: Bool) -> Int { mib(FitCalculator.workingBytes(info, contextLength: context, flashAttention: flash) - base) }
        expect(abs(extra(8192, true) - 39) <= 3 && abs(extra(32768, true) - 159) <= 6)
        expect(abs(extra(8192, false) - 272) <= 12 && abs(extra(32768, false) - 1088) <= 12)
        expect(FitCalculator.workingBytes(info, contextLength: 8192, flashAttention: true) >= 62 * MIB, "never below what was measured")
    }

    test("Plan: 3B and 8B models go wholly on an 8 GB card, with the context kept inside it")
    {
        var choices = LoadChoices.automatic
        choices.flashAttention = false
        for (info, layers) in [(llama3B, 29), (llama8B, 33)]
        {
            let plan = FitCalculator.plan(info: info, budget: intelBudget(), choices: choices)
            expectEqual(plan.strategy, .allOnCard)
            expectEqual(plan.verdict, .fitsOnGPU)
            expectEqual(plan.gpuLayers, layers)
            expectEqual(plan.contextLength, 8192)
            expect(plan.gpuBytes <= intelBudget().gpuBytes)
        }
        let wide = FitCalculator.plan(info: llama8B, budget: intelBudget(), preferredContext: 32768, choices: choices)
        expectEqual(wide.strategy, .allOnCard)
        expectEqual(wide.contextLength, 8192)
        expect(wide.notes.contains { $0.contains("Context reduced") })
        expectEqual(FitCalculator.plan(info: llama3B, budget: intelBudget(), preferredContext: 16384, choices: choices).contextLength, 16384)
    }

    test("Plan: 3B and 8B models fit in 24 GB of shared memory")
    {
        let shared = MemoryBudget.unifiedMemory(ramBytes: 24 * GIB)
        for info in [llama3B, llama8B]
        {
            let plan = FitCalculator.plan(info: info, budget: shared)
            expectEqual(plan.verdict, .fitsOnGPU)
            expectEqual(plan.strategy, .allOnCard)
            expectEqual(plan.contextLength, 8192)
            expectEqual(plan.gpuLayers, info.blockCount + 1)
            expectEqual(plan.cpuExpertLayers, 0)
            expect(plan.headline.contains("memory"))
        }
    }

    test("Plan: the 35B mixture-of-experts model keeps its experts in memory and every layer on the 8 GB card")
    {
        let info = expertModel()
        expect(info.isMixtureOfExperts)
        var choices = LoadChoices.automatic
        choices.flashAttention = false
        let plan = FitCalculator.plan(info: info, budget: intelBudget(), choices: choices)
        expectEqual(plan.strategy, .expertsInMemory)
        expectEqual(plan.verdict, .partlyOnCPU)
        expectEqual(plan.gpuLayers, 41, "every layer on the card")
        expectEqual(plan.cpuExpertLayers, 40, "every layer's experts in memory")
        expectEqual(plan.contextLength, 8192)
        //Measured with --cpu-moe at 8,192 tokens: 3,059 MiB on the card, 2,441 of it weights
        expectEqual(mib(plan.gpuWeightsBytes), 2441)
        expect(abs(mib(plan.gpuBytes) - 3059) <= 120, "card \(mib(plan.gpuBytes))")
        expect(plan.gpuBytes <= intelBudget().gpuBytes)
        expect(plan.ramBytes > 28 * GIB && plan.ramBytes <= intelBudget().ramLimitBytes, "memory \(mib(plan.ramBytes))")
        expect(plan.notes.contains { $0.contains("mixture-of-experts") })
        expect(plan.headline.contains("Experts in memory"))

        let wide = FitCalculator.plan(info: info, budget: intelBudget(), preferredContext: 131072, choices: choices)
        expectEqual(wide.strategy, .expertsInMemory)
        expect(wide.contextLength >= 16384 && wide.contextLength < 131072, "context \(wide.contextLength)")
        expect(wide.gpuBytes <= intelBudget().gpuBytes)

        var options = EngineArguments.Options(modelPath: "/m-00001-of-00002.gguf", port: 1, contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
        options.cpuExpertLayers = plan.cpuExpertLayers
        options.blockCount = info.blockCount
        let arguments = EngineArguments.build(engine: engine(backend: "vulkan", defaultArgs: ["--flash-attn", "off"]), options: options)
        expect(arguments.contains("--cpu-moe") && !arguments.contains("--n-cpu-moe"))
        expectEqual(arguments.firstIndex(of: "--n-gpu-layers").map { arguments[$0 + 1] }, "41")
    }

    test("Plan: the expert placement can be fixed by hand, and an engine without the option is never given it")
    {
        let info = expertModel()
        var choices = LoadChoices.automatic
        choices.flashAttention = false

        //4 of the 40 layers keep their experts on the card
        choices.cpuExpertLayers = 36
        let some = FitCalculator.plan(info: info, budget: intelBudget(), choices: choices)
        expectEqual(some.cpuExpertLayers, 36)
        expectEqual(some.strategy, .expertsInMemory)
        expect(some.gpuWeightsBytes > (2441 + 3000) * MIB, "four layers of experts join the card")
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: some.contextLength, gpuLayers: some.gpuLayers)
        options.cpuExpertLayers = 36
        options.blockCount = 40
        let arguments = EngineArguments.build(engine: engine(backend: "vulkan"), options: options)
        expectEqual(arguments.firstIndex(of: "--n-cpu-moe").map { arguments[$0 + 1] }, "36")
        //An older engine only has the all-or-nothing switch, so all experts stay in memory
        let older = EngineCapabilities.parse(help: "-cmoe,  --cpu-moe          keep all experts in the CPU\n-ngl, --n-gpu-layers N   layers\n")
        let fallback = EngineArguments.build(engine: engine(backend: "vulkan"), options: options, capabilities: older)
        expect(fallback.contains("--cpu-moe") && !fallback.contains("--n-cpu-moe"))

        choices.cpuExpertLayers = 0
        let none = FitCalculator.plan(info: info, budget: intelBudget(), choices: choices)
        expectEqual(none.strategy, .processorOnly)
        expectEqual(none.gpuLayers, 0)
        expectEqual(none.verdict, .partlyOnCPU)
        let ancient = EngineCapabilities.parse(help: "-ngl, --n-gpu-layers N   layers\n")
        expect(!ancient.supportsExpertPlacement)
        options.cpuExpertLayers = 40
        expect(!EngineArguments.build(engine: engine(backend: "vulkan"), options: options, capabilities: ancient).contains { $0.contains("moe") })
    }

    test("Plan: the 35B model is too big for 24 GB of shared memory")
    {
        let plan = FitCalculator.plan(info: expertModel(), budget: .unifiedMemory(ramBytes: 24 * GIB))
        expectEqual(plan.verdict, .tooBig)
        expectEqual(plan.cpuExpertLayers, 0, "keeping experts apart means nothing where memory is shared")
        expect(plan.notes.contains { $0.contains("can spare") })
    }

    test("Plan: with no tensor table a mixture-of-experts model is still planned with its experts in memory")
    {
        var info = expertModel()
        info.layout = nil
        info.fileBytes = 33_546 * MIB
        var choices = LoadChoices.automatic
        choices.flashAttention = false
        let plan = FitCalculator.plan(info: info, budget: intelBudget(), choices: choices)
        expectEqual(plan.strategy, .expertsInMemory)
        expectEqual(plan.cpuExpertLayers, 40)
        expect(plan.gpuBytes <= intelBudget().gpuBytes)
    }

    test("Plan: a processor-only budget plans for normal memory and says so")
    {
        let budget = MemoryBudget.processorOnly(ramBytes: 64 * GIB)
        let plan = FitCalculator.plan(info: llama3B, budget: budget)
        expectEqual(plan.verdict, .partlyOnCPU, "not \"too big\"")
        expectEqual(plan.strategy, .processorOnly)
        expectEqual(plan.gpuLayers, 0)
        expectEqual(plan.contextLength, 8192)
        expectEqual(plan.gpuBytes, 0)
        expectEqual(plan.headline, "Runs on the processor")
        expect(plan.notes.contains { $0.contains("no graphics card") })
        expectEqual(FitCalculator.plan(info: expertModel(), budget: budget).strategy, .processorOnly)
        var huge = llama8B
        huge.layout = nil
        huge.fileBytes = 80 * GIB
        expectEqual(FitCalculator.plan(info: huge, budget: budget).verdict, .tooBig)
        //A hand-picked layer count cannot use a card that is not there
        expectEqual(FitCalculator.estimate(info: llama3B, contextLength: 4096, gpuLayers: 29, budget: budget).gpuLayers, 0)
    }

    test("Plan: a model trained with a short context gets all of it and stays on the card")
    {
        var tiny = denseModel(fileMiB: 300, inputMiB: 20, layers: 12, embedding: 768, heads: 12, headsKV: 12)
        tiny.contextLength = 512
        expectEqual(FitCalculator.contextSteps(upTo: 512), [512])
        expectEqual(FitCalculator.contextSteps(upTo: 0), [])
        for budget in [MemoryBudget.unifiedMemory(ramBytes: 24 * GIB), intelBudget()]
        {
            let plan = FitCalculator.plan(info: tiny, budget: budget)
            expectEqual(plan.verdict, .fitsOnGPU)
            expectEqual(plan.contextLength, 512)
            expectEqual(plan.gpuLayers, 13)
        }
    }

    test("Plan: choices fixed by hand are kept and the rest is planned around them")
    {
        var choices = LoadChoices.automatic
        choices.flashAttention = false
        choices.contextLength = 32768
        let split = FitCalculator.plan(info: llama8B, budget: intelBudget(), choices: choices)
        expectEqual(split.contextLength, 32768)
        expectEqual(split.strategy, .splitLayers)
        expect(split.gpuLayers > 0 && split.gpuLayers < 33)
        expect(split.gpuBytes <= intelBudget().gpuBytes)
        expect(split.notes.contains { $0.contains("smaller context") }, "the note says full offload at a smaller context is faster")
        choices = LoadChoices(contextLength: nil, gpuLayers: 33, cpuExpertLayers: nil, flashAttention: false)
        let fixed = FitCalculator.plan(info: llama8B, budget: intelBudget(), preferredContext: 32768, choices: choices)
        expectEqual(fixed.gpuLayers, 33)
        expectEqual(fixed.contextLength, 8192)
        choices.flashAttention = true
        var standard = intelBudget()
        standard.workingRule = .standard
        expect(FitCalculator.plan(info: llama8B, budget: standard, preferredContext: 32768, choices: choices).contextLength > 8192)
    }

    test("Engine: the Intel engine's own engine.json is read and honoured")
    {
        let file = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-x86_64-vulkan/engine.json")
        let manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: file))
        let intel = Engine(manifest: manifest, folder: file.deletingLastPathComponent())
        expectEqual(manifest.gpu?.safeBudgetMB, 7150)
        expectEqual(intel.cpuOnlyArgs, ["--device", "none", "--gpu-layers", "0"])
        expect(intel.locksFlashAttention && !intel.flashAttentionDefault, "its defaultArgs turn flash attention off for good")
        expect(!intel.flashAttention(choice: true), "no per-model setting can turn it back on")

        //8,176 is what Metal reports on the 2019 MacBook Pro
        let cards = [GraphicsCard(name: "AMD Radeon Pro 5500M", memoryBytes: 8176 * MIB, unified: false, lowPower: false),
                     GraphicsCard(name: "Intel UHD Graphics 630", memoryBytes: 1536 * MIB, unified: true, lowPower: true)]
        let budget = intel.budget(ramBytes: 64 * GIB, cards: cards)
        expect(!budget.unified)
        expectEqual(mib(budget.gpuBytes), 7150)
        expectEqual(mib(budget.cardBytes), 8176)
        expectEqual(budget.cardName, "AMD Radeon Pro 5500M")
        expectEqual(budget.workingRule, .measuredVulkan)
        expectEqual(mib(intel.budget(ramBytes: 64 * GIB, cards: []).gpuBytes), 7150)
        for (size, usable) in [(4080, 3054), (16368, 15342)]
        {
            let other = [GraphicsCard(name: "Another card", memoryBytes: UInt64(size) * MIB, unified: false, lowPower: false)]
            expectEqual(mib(intel.budget(ramBytes: 64 * GIB, cards: other).gpuBytes), usable, "the same part is kept free on any card")
        }
        expect(intel.budget(ramBytes: 64 * GIB, cards: [cards[1]]).processorOnly, "only built-in graphics: the engine's own card is not in this Mac")

        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 4000, contextLength: 8192, gpuLayers: 33)
        options.flashAttention = EngineArguments.flashAttentionArgument(engine: intel, choice: true)
        options.threads = 8
        let onCard = EngineArguments.build(engine: intel, options: options)
        expectEqual(onCard, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "4000", "--ctx-size", "8192", "--n-gpu-layers", "33",
                             "--threads", "8", "--no-webui", "--jinja", "--no-context-shift", "--parallel", "1", "-lv", "4", "--flash-attn", "off", "--cache-ram", "0"])
        //A bare zero still uses the card on this engine, so cpuOnlyArgs replaces it
        options.gpuLayers = 0
        let onProcessor = EngineArguments.build(engine: intel, options: options)
        expect(!onProcessor.contains("--n-gpu-layers"))
        expectEqual(onProcessor.firstIndex(of: "--device").map { Array(onProcessor[$0...($0 + 3)]) }, ["--device", "none", "--gpu-layers", "0"])
        expectEqual(intel.environment["GGML_VK_VISIBLE_DEVICES"], "0")
    }

    test("Engine: what the Intel engine measured for a mixture-of-experts model is read from its engine.json")
    {
        let intel = try intelEngine()
        let tuning = intel.tuning["qwen4exp"]
        expect(tuning?.preferProcessor == true, "preferredLayout cpuOnly")
        expectEqual(tuning?.cacheBytesPerToken, 25600)
        expectEqual(tuning?.cacheFixedBytes, 63 * MIB)
        expectEqual(tuning?.maxContextExpertsInMemory, 65536)
        expectEqual(tuning?.draftCardBytes, 45 * MIB)
        expect(tuning?.source.contains("Qwen4-35B-A3B") == true)
        //Straight lines between the measured sizes, then the last slope carries on
        expectEqual(tuning?.workingBytes(contextLength: 8192), 355 * MIB)
        expectEqual(tuning?.workingBytes(contextLength: 12288), 544 * MIB)
        expectEqual(tuning?.workingBytes(contextLength: 65536), 2413 * MIB)
        expectEqual(tuning?.workingBytes(contextLength: 81920), (2835 + 422) * MIB)
        expect((tuning?.workingBytes(contextLength: 4096) ?? 0) < 355 * MIB)
        expect(ArchitectureTuning().workingBytes(contextLength: 8192) == nil, "nothing measured, nothing claimed")
        expectEqual(intel.budget(ramBytes: 64 * GIB, cards: []).tuning["qwen4exp"], tuning, "the planner gets them with the budget")

        var info = expertModel()
        expect(intel.draft(for: info) == nil, "no block in the header, no drafting")
        info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
        info.layout?.hasDraftBlock = true
        expectEqual(intel.draft(for: info)?.args, ["--spec-type", "draft-mtp"])
        expectEqual(intel.draft(for: info)?.type, "draft-mtp")
        expectEqual(intel.draft(for: info)?.nMax, 3)
        info.architecture = "llama"
        expect(intel.draft(for: info) == nil, "another architecture has no entry")
        expectEqual(intel.manifest.architectures?.value?["qwen4exp"]?.value?.moeCacheMB, 0)
        expectEqual(intel.manifest.architectures?.value?["qwen4exp"]?.value?.drafters, [])

        //Never more threads than real cores
        expect(intel.capsThreads(for: expertModel()) && !intel.capsThreads(for: llama8B) && !intel.capsThreads(for: nil))
        expectEqual(EngineTuning.threads(user: 16, engine: intel, capped: true, fast: 8, physical: 8), 8)
        expectEqual(EngineTuning.threads(user: 16, engine: intel, capped: false, fast: 8, physical: 8), 16)
        expectEqual(EngineTuning.threads(user: nil, engine: intel, capped: true, fast: 8, physical: 8), 8)
        expectEqual(EngineTuning.threads(user: 6, engine: intel, capped: true, fast: 8, physical: 8), 6)
        let ownThreads = engine(defaultArgs: ["--threads", "16"])
        expect(EngineTuning.threads(user: nil, engine: ownThreads, capped: false, fast: 8, physical: 8) == nil, "the engine's own argument stands")
        expectEqual(EngineTuning.threads(user: nil, engine: ownThreads, capped: true, fast: 8, physical: 8), 8)
        expect(EngineTuning.physicalCores() >= EngineTuning.fastCores() && EngineTuning.fastCores() >= 1)

        let reasoning = intel.manifest.reasoning?.value
        expectEqual(reasoning?.offRequestBody?["chat_template_kwargs"]?["enable_thinking"], .bool(false))
        expectEqual(reasoning?.budgetRequestKey, "reasoning_budget_tokens")
        expectEqual(reasoning?.budgetMessageKey, "reasoning_budget_message")
        expectEqual(reasoning?.offArgs, ["--reasoning", "off"])
    }

    test("Engine: a per-architecture key of the wrong shape is ignored, and the engine is still used")
    {
        let json = """
        {"id":"x","arch":"x86_64","backend":"vulkan","server":"bin/llama-server","moe":5,"reasoning":[1,2],
         "architectures":{"bad":{"kvBytesPerContextToken":"lots"},"worse":7,
                          "good":{"preferredLayout":"cpuOnly","computeMBByContext":{"8192":100,"junk":5,"0":9},"futureKey":{"a":1},
                                  "draft":{"type":"draft-mtp","args":["--spec-type","draft-mtp"],"requiresMetadata":"good.nextn_predict_layers"}}}}
        """
        let manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(json.utf8))
        let odd = Engine(manifest: manifest, folder: URL(fileURLWithPath: "/tmp/e"))
        expectEqual(Array(odd.tuning.keys), ["good"])
        expect(odd.tuning["good"]?.preferProcessor == true)
        expectEqual(odd.tuning["good"]?.workingBytesByContext, [8192: 100 * MIB])
        expect(odd.manifest.moe?.value == nil && odd.manifest.reasoning?.value == nil)
        expect(!odd.capsThreads(for: expertModel()))
        expect(engine(backend: "vulkan").tuning.isEmpty && engine(backend: "vulkan").budget(ramBytes: 64 * GIB, cards: []).tuning.isEmpty)
        let again = try JSONDecoder().decode(EngineManifest.self, from: JSONEncoder().encode(manifest))
        expectEqual(again.architectures, manifest.architectures)
        expectEqual(Engine(manifest: again, folder: odd.folder).tuning, odd.tuning)
    }

    test("GGUF: the expert count and the model's own drafting block are read from the header")
    {
        let folder = temporaryFolder("nextn")
        var builder = ModelFileBuilder.smallExpertModel()
        builder.uint32("qwen4exp.nextn_predict_layers", 1)
        let file = folder.appendingPathComponent("drafting.gguf")
        try builder.data().write(to: file)
        let info = try GGUF.read(url: file)
        expectEqual(info.expertCount, 16)
        expectEqual(info.nextnPredictLayers, 1)
        expectEqual(info.count(ofKey: "qwen4exp.nextn_predict_layers"), 1)
        expectEqual(info.count(ofKey: "qwen4exp.nothing_like_this"), 0)
        let plain = folder.appendingPathComponent("plain.gguf")
        try ModelFileBuilder.smallExpertModel().data().write(to: plain)
        expectEqual(try GGUF.read(url: plain).nextnPredictLayers, 0)
    }

    test("Plan: a mixture-of-experts model too big for the card runs on the processor where the engine measured that as faster")
    {
        let intel = try intelEngine()
        var budget = intel.budget(ramBytes: 64 * GIB, cards: [])
        budget.tuning["qwen4exp"]?.layouts = []
        budget.tuning["qwen4exp"]?.defaultLayout = ""
        let info = expertModel()
        let plan = FitCalculator.plan(info: info, budget: budget)
        expectEqual(plan.strategy, .processorPreferred)
        expect(plan.layoutID.isEmpty && plan.layoutName.isEmpty)
        expect(plan.strategy.nothingOnCard)
        expectEqual(plan.gpuLayers, 0)
        expectEqual(plan.gpuBytes, 0, "nothing is asked of the card")
        expectEqual(plan.contextLength, 8192)
        expect(plan.verdict != .tooBig)
        expectEqual(plan.notes.first, FitNumbers.PROCESSOR_PREFERRED_TEXT + ".")
        expect(plan.headline.hasPrefix("Runs on the processor: faster than sharing whole layers with the graphics card"))
        expect(plan.figureSource.contains("Qwen4-35B-A3B"), "the tooltip can say where the figures came from")
        //200 + 63 MiB of cache and 355 MiB of working memory at 8,192
        expectEqual(mib(plan.contextBytes), 263)
        expectEqual(mib(plan.overheadBytes), 355 + mib(FitNumbers.HOST_OVERHEAD_BYTES))
        expect(plan.ramBytes > info.weightBytes && plan.ramBytes < info.weightBytes + 2 * GIB, "the model, a small cache and working memory: \(mib(plan.ramBytes)) MiB")

        let listed = DiscoverFit.fit(fileBytes: info.fileBytes, info: info, budget: budget)
        expectEqual(listed.label, "Runs on the processor")
        expectEqual(listed.detail, FitNumbers.PROCESSOR_PREFERRED_TEXT)
        expect(listed.onProcessor && listed.preferred && listed.canRun)
        expect(!DiscoverFit.fit(fileBytes: info.fileBytes, budget: budget).preferred, "from the size alone nothing is known of the layout")

        //Normal memory is the limit here, not the card
        let long = FitCalculator.plan(info: info, budget: budget, preferredContext: 262_144)
        expectEqual(long.strategy, .processorPreferred)
        expectEqual(long.contextLength, 131_072)
        expect(long.ramBytes <= budget.ramLimitBytes)

        var plainBudget = budget
        plainBudget.tuning = [:]
        expectEqual(FitCalculator.plan(info: info, budget: plainBudget).strategy, .processorPreferred, "nor is a model nobody measured split")
        expect(FitCalculator.plan(info: info, budget: plainBudget).notes.first?.hasPrefix(FitNumbers.SPLIT_EXPERTS_TEXT) == true, "without a claim to have measured it")
        plainBudget.expertTuning = nil
        expectEqual(FitCalculator.plan(info: info, budget: plainBudget).strategy, .expertsInMemory)
        expectEqual(FitCalculator.plan(info: info, budget: intelBudget()).strategy, .expertsInMemory)

        var small = info
        var layout = GGUFLayout()
        layout.blockBytes = Array(repeating: 90 * MIB, count: 40)
        layout.expertBytes = Array(repeating: 60 * MIB, count: 40)
        layout.inputBytes = 100 * MIB
        layout.outputBytes = 100 * MIB
        layout.tensorCount = 1
        small.layout = layout
        small.fileBytes = layout.totalBytes
        let whole = FitCalculator.plan(info: small, budget: budget)
        expectEqual(whole.strategy, .allOnCard)
        expectEqual(whole.gpuLayers, whole.totalLayers)
        expect(!whole.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING))

        expectEqual(FitCalculator.plan(info: llama8B, budget: budget), FitCalculator.plan(info: llama8B, budget: plainBudget))
        expectEqual(FitCalculator.plan(info: llama3B, budget: budget), FitCalculator.plan(info: llama3B, budget: plainBudget))
        var shared = MemoryBudget.unifiedMemory(ramBytes: 64 * GIB)
        shared.tuning = budget.tuning
        expectEqual(FitCalculator.plan(info: info, budget: shared).strategy, .allOnCard)
    }

    test("Plan: the card layout can still be chosen for such a model, with the reason not to")
    {
        let intel = try intelEngine()
        let budget = intel.budget(ramBytes: 64 * GIB, cards: [])
        let info = expertModel()
        var choices = LoadChoices(gpuLayers: 41)
        var plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
        expectEqual(plan.strategy, .expertsInMemory)
        expectEqual(plan.gpuLayers, 41)
        expect(plan.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING), "\(plan.notes)")
        expectEqual(mib(plan.gpuBytes), 3059, "the card memory the Intel Mac measured at 8,192")
        choices.drafting = true
        expectEqual(mib(FitCalculator.plan(info: info, budget: budget, choices: choices).gpuBytes), 3104, "and 45 MiB more with drafting")
        plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(cpuExpertLayers: 40))
        expectEqual(plan.strategy, .expertsInMemory)
        expect(plan.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING))
        plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(gpuLayers: 0))
        expectEqual(plan.strategy, .processorOnly)
        expect(!plan.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING))
        //The card layout is refused past the largest context tested, even if the sums say yes
        plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(contextLength: 73_728, gpuLayers: 41))
        expectEqual(plan.verdict, .tooBig)
        expect(plan.notes.contains { $0.contains("65536") }, "\(plan.notes)")
        plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(contextLength: 65_536, gpuLayers: 41))
        expect(plan.verdict != .tooBig, "65,536 is the measured ceiling and still loads: \(mib(plan.gpuBytes)) MiB")
    }

    test("Engine: drafting is passed only when the engine's help lists it and the model has the block")
    {
        let intel = try intelEngine()
        var info = expertModel()
        info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
        info.layout?.hasDraftBlock = true
        let plan = FitCalculator.plan(info: info, budget: intel.budget(ramBytes: 64 * GIB, cards: []))
        var options = EngineArguments.Options(modelPath: "/models/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", port: 4000,
                                              contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
        options.flashAttention = EngineArguments.flashAttentionArgument(engine: intel, choice: nil)
        options.threads = EngineTuning.threads(user: nil, engine: intel, capped: intel.capsThreads(for: info), fast: 8, physical: 8)
        options.cpuExpertLayers = plan.cpuExpertLayers
        options.blockCount = info.blockCount
        options.draftType = intel.draft(for: info)?.type
        options.draftArgs = intel.draft(for: info)?.args ?? []

        let help = """
        -t,    --threads N                      number of CPU threads to use during generation (default: -1)
        -c,    --ctx-size N                     size of the prompt context
        -fa,   --flash-attn [on|off|auto]       set Flash Attention use
        -dev,  --device <dev1,dev2,..>          comma-separated list of devices to use for offloading
        -ngl,  --gpu-layers, --n-gpu-layers N   max. number of layers to store in VRAM
        -cmoe, --cpu-moe                        keep all Mixture of Experts (MoE) weights in the CPU
        -ncmoe, --n-cpu-moe N                   keep the Mixture of Experts (MoE) weights of the first N layers in the CPU
        -np,   --parallel N                     number of server slots
        -lv,   --verbosity, --log-verbosity N   Set the verbosity threshold
        --no-webui                              disable the Web UI
        --jinja, --no-jinja                     whether to use jinja template engine for chat
        --context-shift, --no-context-shift     whether to use context shift
        -a,    --alias STRING                   set alias for model name
        --cache-ram N                           set the maximum cache size in MiB
        """
        let listed = EngineCapabilities.parse(help: help + "\n--spec-type none,draft-simple,draft-eagle3,draft-mtp,draft-dflash,ngram-simple\n                                        comma-separated list of types of speculative decoding to use (default:\n                                        none)")
        expectEqual(listed.specTypes, ["none", "draft-simple", "draft-eagle3", "draft-mtp", "draft-dflash", "ngram-simple"])
        expect(listed.supportsDraft("draft-mtp") && !listed.supportsDraft("draft-zzz") && !EngineCapabilities.unknown.supportsDraft("draft-mtp"))
        let bracketed = EngineCapabilities.parse(help: "--spec-type [none|draft-mtp]            type of speculative decoding (default: none)")
        expectEqual(bracketed.specTypes, ["none", "draft-mtp"])

        let arguments = EngineArguments.build(engine: intel, options: options, capabilities: listed)
        expectEqual(arguments, ["--model", "/models/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "--host", "127.0.0.1", "--port", "4000",
                                "--ctx-size", "8192", "--device", "none", "--gpu-layers", "0", "--spec-type", "draft-mtp",
                                "--threads", "8", "--no-webui", "--jinja", "--no-context-shift", "--parallel", "1", "-lv", "4",
                                "--flash-attn", "off", "--cache-ram", "0"])
        let line = EngineArguments.commandLine(engine: intel, arguments: arguments)
        expect(line.hasSuffix("/Engines/macos-x86_64-vulkan/bin/llama-server --model /models/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf --host 127.0.0.1 --port 4000 --ctx-size 8192 --device none --gpu-layers 0 --spec-type draft-mtp --threads 8 --no-webui --jinja --no-context-shift --parallel 1 -lv 4 --flash-attn off --cache-ram 0"), line)
        expect(!arguments.contains("--cpu-moe") && !arguments.contains("--n-gpu-layers") && !arguments.contains("--moe-cache-mib"))

        //Never pass --spec-type to an engine that does not list it
        expect(!EngineArguments.build(engine: intel, options: options, capabilities: EngineCapabilities.parse(help: help)).contains("--spec-type"))
        let other = EngineCapabilities.parse(help: help + "\n--spec-type none,draft-simple                 types of speculative decoding")
        expect(!EngineArguments.build(engine: intel, options: options, capabilities: other).contains("--spec-type"))
        expect(!EngineArguments.build(engine: intel, options: options).contains("--spec-type"), "nor one that could not be asked")
        var noBlock = options
        noBlock.draftType = intel.draft(for: expertModel())?.type
        noBlock.draftArgs = intel.draft(for: expertModel())?.args ?? []
        expect(!EngineArguments.build(engine: intel, options: noBlock, capabilities: listed).contains("--spec-type"))
        expect(noBlock != options)
        var onCard = options
        onCard.gpuLayers = 41
        onCard.cpuExpertLayers = 40
        let card = EngineArguments.build(engine: intel, options: onCard, capabilities: listed)
        expectEqual(Array(card[8..<13]), ["--n-gpu-layers", "41", "--cpu-moe", "--spec-type", "draft-mtp"])
        let own = engine(backend: "vulkan", defaultArgs: ["--spec-type", "none"])
        expectEqual(EngineArguments.build(engine: own, options: options, capabilities: listed).filter { $0 == "--spec-type" }.count, 1)
    }

    test("Layering: the engine's list of layerings is read, and entries that cannot be used are left out")
    {
        let intel = try intelWithOwnTier()
        let tuning = intel.tuning["qwen4exp"]
        expectEqual(tuning?.layouts.map { $0.id }, ["processor-draft", "card-shared", "tiered"])
        expectEqual(tuning?.defaultLayout, "processor-draft")
        expectEqual(tuning?.layouts.map { $0.strategy }, [.processor, .expertsInMemory, .tiered])
        expectEqual(tuning?.layouts.map { $0.experimental }, [false, false, true])
        expectEqual(tuning?.layouts.last?.title, "Tiered (experimental)")
        expect(tuning?.layouts.first?.explanation.hasSuffix("Measured: 9 to 11 tokens a second on a 2019 MacBook Pro.") == true)
        expect(tuning?.layouts.last?.explanation.hasPrefix("Experimental. ") == true)
        expect(tuning?.preferProcessor == true, "preferredLayout is still there for an app that does not know layouts")

        //Bad entries are skipped one by one
        let json = """
        {"id":"x","arch":"x86_64","backend":"vulkan","server":"bin/llama-server","env":{"A":"engine","B":"engine"},
         "architectures":{
           "good":{"defaultLayout":"two","layouts":[
              7, "text", {"id":"no-args","strategy":"processor"}, {"args":["--x"],"strategy":"processor"},
              {"id":"odd-strategy","args":["--x"],"strategy":"sideways"},
              {"id":"odd-placeholder","args":["--x","${SOMETHING}"],"strategy":"tiered"},
              {"id":"placeholder-without-tier","args":["--x","${TIER_MB}"],"strategy":"processor"},
              {"id":"one","args":["--device","none"],"strategy":"Processor","futureKey":[1,2]},
              {"id":"one","args":["--twice"],"strategy":"processor"},
              {"id":"two","name":"Second","summary":"No full stop","args":["--gpu-layers","99","--tier","${TIER_MB}"],"strategy":"tiered",
               "env":{"B":"layout","C":"${ENGINE_DIR}/lib"},"cardBudgetMB":1024,"requiresMetadata":"good.special","measured":"12 a second","experimental":true},
              {"id":"three","args":["--x"],"strategy":"processor","experimental":"yes"}]},
           "exact":{"defaultLayout":"missing","layouts":[{"id":"fixed","args":["--tier","${TIER_MB}"],"strategy":"tiered","cardMemoryMB":2048}]},
           "notalist":{"layouts":5,"defaultLayout":9,"preferredLayout":"cpuOnly"},
           "none":{"preferredLayout":"cpuOnly"}}}
        """
        let odd = Engine(manifest: try JSONDecoder().decode(EngineManifest.self, from: Data(json.utf8)), folder: URL(fileURLWithPath: "/tmp/e"))
        expectEqual(odd.tuning["good"]?.layouts.map { $0.id }, ["one", "two"])
        expectEqual(odd.tuning["good"]?.layouts.first?.name, "one", "no name: the id stands in")
        expectEqual(odd.tuning["good"]?.layouts.first?.args, ["--device", "none"], "the first of two with one id is kept")
        expectEqual(odd.tuning["good"]?.defaultLayout, "two")
        let second = odd.tuning["good"]?.layouts.last
        expectEqual(second?.tierLimitBytes, 1024 * MIB)
        expectEqual(second?.environment, ["B": "layout", "C": "/tmp/e/lib"])
        expectEqual(second?.explanation, "Experimental. No full stop. Measured: 12 a second.")
        expectEqual(second?.requiresMetadata, "good.special")
        expectEqual(odd.tuning["exact"]?.layouts.first?.tierBytes, 2048 * MIB)
        expectEqual(odd.tuning["exact"]?.defaultLayout, "", "a default that names nothing in the list is no default")
        expect(odd.tuning["notalist"]?.layouts.isEmpty == true && odd.tuning["notalist"]?.preferProcessor == true, "the rest of the entry still counts")
        expect(odd.tuning["none"]?.layouts.isEmpty == true && odd.tuning["none"]?.defaultLayout == "")

        let help = EngineCapabilities.parse(help: "-dev,  --device <dev>   devices\n-ngl,  --gpu-layers, --n-gpu-layers N   layers\n-cmoe, --cpu-moe   keep experts")
        expectEqual(intel.tuning(capabilities: help)["qwen4exp"]?.layouts.map { $0.id }, ["processor-draft", "card-shared"])
        let bare = EngineCapabilities.parse(help: "-ngl,  --gpu-layers, --n-gpu-layers N   layers\n-cmoe, --cpu-moe   keep experts")
        expectEqual(intel.tuning(capabilities: bare)["qwen4exp"]?.defaultLayout, "", "with its default gone the engine has none")
        expect(intel.tuning(capabilities: bare)["qwen4exp"]?.preferProcessor == true)

        let file = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-arm64-metal/engine.json")
        let metal = Engine(manifest: try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: file)), folder: file.deletingLastPathComponent())
        expect(metal.tuning.isEmpty && engine(backend: "vulkan").tuning.isEmpty)
    }

    test("Layering: each of the Intel engine's three layerings gives its own command line")
    {
        let intel = try intelWithOwnTier()
        var info = expertModel()
        info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
        info.layout?.hasDraftBlock = true
        let help = EngineCapabilities.parse(help: """
        -t,    --threads N                      number of CPU threads to use during generation (default: -1)
        -c,    --ctx-size N                     size of the prompt context
        -fa,   --flash-attn [on|off|auto]       set Flash Attention use
        -dev,  --device <dev1,dev2,..>          comma-separated list of devices to use for offloading
        -ngl,  --gpu-layers, --n-gpu-layers N   max. number of layers to store in VRAM
        -cmoe, --cpu-moe                        keep all Mixture of Experts (MoE) weights in the CPU
        -ncmoe, --n-cpu-moe N                   keep the Mixture of Experts (MoE) weights of the first N layers in the CPU
        --moe-cache-mib N                       graphics memory for the most used experts
        --moe-cache-cpu-share F                 share of expert work left to the processor
        -np,   --parallel N                     number of server slots
        -lv,   --verbosity, --log-verbosity N   Set the verbosity threshold
        --no-webui                              disable the Web UI
        --jinja, --no-jinja                     whether to use jinja template engine for chat
        --context-shift, --no-context-shift     whether to use context shift
        --cache-ram N                           set the maximum cache size in MiB
        --spec-type none,draft-simple,draft-mtp  types of speculative decoding to use
        """)
        let budget = intel.budget(ramBytes: 64 * GIB, cards: [], capabilities: help)

        func line(_ layering: String?, drafting: Bool = true, choices: LoadChoices = .automatic) -> (plan: LoadEstimate, options: EngineArguments.Options, text: String)
        {
            var choices = choices
            choices.layering = layering
            choices.flashAttention = intel.flashAttention(choice: nil)
            choices.drafting = drafting
            let plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
            var options = EngineArguments.Options(modelPath: "/models/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", port: 4000,
                                                  contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
            options.flashAttention = EngineArguments.flashAttentionArgument(engine: intel, choice: nil)
            options.threads = EngineTuning.threads(user: nil, engine: intel, capped: intel.capsThreads(for: info), fast: 8, physical: 8)
            options.cpuExpertLayers = plan.cpuExpertLayers
            options.blockCount = info.blockCount
            EngineArguments.follow(plan, options: &options)
            if drafting
            {
                options.draftType = intel.draft(for: info)?.type
                options.draftArgs = intel.draft(for: info)?.args ?? []
            }
            let arguments = EngineArguments.build(engine: intel, options: options, capabilities: help)
            return (plan, options, "llama-server " + arguments.joined(separator: " "))
        }
        let start = "llama-server --model /models/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf --host 127.0.0.1 --port 4000 --ctx-size 8192 "
        let rest = " --threads 8 --no-webui --jinja --no-context-shift --parallel 1 -lv 4 --flash-attn off --cache-ram 0"

        //Automatic is the engine's default, the processor with drafting
        let automatic = line(nil)
        expectEqual(automatic.plan.layoutID, "processor-draft")
        expectEqual(automatic.plan.layoutName, "Processor")
        expectEqual(automatic.plan.strategy, .processorPreferred)
        expectEqual(automatic.text, start + "--device none --gpu-layers 0 --spec-type draft-mtp" + rest)
        expectEqual(line("processor-draft").text, automatic.text)
        expectEqual(automatic.plan.gpuBytes, 0)
        expect(automatic.plan.headline.hasPrefix("Layering: Processor. Runs on the processor"), automatic.plan.headline)
        expectEqual(automatic.plan.notes, ["The whole model runs on the processor, and its own drafting block guesses ahead when the file has one. Measured: 9 to 11 tokens a second on a 2019 MacBook Pro."])
        expectEqual(line(nil, drafting: false).text, start + "--device none --gpu-layers 0" + rest)

        let shared = line("card-shared")
        expectEqual(shared.plan.layoutID, "card-shared")
        expectEqual(shared.plan.strategy, .expertsInMemory)
        expectEqual(shared.plan.gpuLayers, 41)
        expectEqual(shared.plan.cpuExpertLayers, 40)
        expectEqual(shared.text, start + "--gpu-layers 99 --cpu-moe --spec-type draft-mtp" + rest)
        expectEqual(mib(shared.plan.gpuBytes), 3104, "the card memory measured for this layout, with drafting")
        expect(!shared.plan.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING) && shared.plan.notes.first?.contains("can pause for seconds") == true,
               "its own sentence says what to expect")

        //The most used experts get what the card has left, less a margin
        let tiered = line("tiered")
        expectEqual(tiered.plan.layoutID, "tiered")
        expectEqual(tiered.plan.strategy, .tiered)
        expectEqual(mib(tiered.plan.tierBytes), 7150 - 3104 - 256)
        expectEqual(mib(tiered.plan.gpuBytes), 7150 - 256)
        expectEqual(tiered.text, start + "--gpu-layers 99 --moe-cache-mib 3790 --moe-cache-cpu-share 0.95 --spec-type draft-mtp" + rest)
        expect(tiered.plan.notes.first?.hasPrefix("Experimental. ") == true)
        expect(tiered.plan.verdict != .tooBig && tiered.plan.ramBytes == shared.plan.ramBytes, "the experts are still read from normal memory")
        var long = LoadChoices.automatic
        long.contextLength = 32768
        expect(line("tiered", choices: long).plan.tierBytes < tiered.plan.tierBytes)
        expectEqual(mib(line("tiered", choices: long).plan.gpuBytes), 7150 - 256)

        //A layer count or expert placement set by hand overrides the layering
        var byHand = LoadChoices.automatic
        byHand.gpuLayers = 41
        let hand = line("tiered", choices: byHand)
        expect(hand.plan.layoutID.isEmpty && hand.options.layoutArgs == nil)
        expectEqual(hand.plan.strategy, .expertsInMemory)
        expect(hand.plan.notes.contains(FitNumbers.CARD_OVERRIDE_WARNING))
        expectEqual(hand.text, start + "--n-gpu-layers 41 --cpu-moe --spec-type draft-mtp" + rest)
        var expertsByHand = LoadChoices.automatic
        expertsByHand.cpuExpertLayers = 40
        expect(line("processor-draft", choices: expertsByHand).plan.layoutID.isEmpty)
        var saved = ModelSettings(contextLength: 16384, gpuLayers: 41, cpuExpertLayers: 12)
        saved.chooseLayering("tiered")
        expectEqual(saved, ModelSettings(contextLength: 16384, layering: "tiered"))
        saved.chooseLayering(nil)
        expect(saved.layering == nil && saved.gpuLayers == nil)

        expectEqual(line("left-over-from-another-engine").text, automatic.text)
        //A different layering needs a reload
        expect(automatic.options != shared.options && shared.options != tiered.options)
    }

    test("Layering: tier size, environment, and models and engines it does not touch")
    {
        let info = expertModel()
        var entry = ArchitectureTuning()
        var exact = LayoutTuning(id: "exact", name: "Exact", strategy: .tiered, args: ["--gpu-layers", "99", "--tier", "${TIER_MB}", "--note=${TIER_MB}mb"])
        exact.tierBytes = 1000 * MIB
        var capped = LayoutTuning(id: "capped", name: "Capped", strategy: .tiered, args: ["--tier", "${TIER_MB}"])
        capped.tierLimitBytes = 512 * MIB
        capped.environment = ["GGML_VK_VISIBLE_DEVICES": "1", "EXTRA": "yes"]
        var needs = LayoutTuning(id: "needs", name: "Needs", strategy: .processor, args: ["--device", "none"])
        needs.requiresMetadata = "qwen4exp.special"
        entry.layouts = [exact, capped, needs]
        var budget = intelBudget()
        budget.tuning = ["qwen4exp": entry]

        expectEqual(FitCalculator.plan(info: info, budget: budget).strategy, .expertsInMemory)
        expect(FitCalculator.plan(info: info, budget: budget).layoutID.isEmpty)
        expectEqual(FitCalculator.layouts(for: info, budget: budget).map { $0.id }, ["exact", "capped"], "one needs a header key this file lacks")
        var withKey = info
        withKey.metadata["qwen4exp.special"] = .unsigned(1)
        expectEqual(FitCalculator.layouts(for: withKey, budget: budget).count, 3)

        var choices = LoadChoices(layering: "exact")
        var plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
        expectEqual(mib(plan.tierBytes), 1000)
        expectEqual(exact.arguments(tierBytes: plan.tierBytes), ["--gpu-layers", "99", "--tier", "1000", "--note=1000mb"])
        choices.layering = "capped"
        plan = FitCalculator.plan(info: info, budget: budget, choices: choices)
        expectEqual(mib(plan.tierBytes), 512)
        exact.tierBytes = 7000 * MIB
        budget.tuning["qwen4exp"]?.layouts[0] = exact
        plan = FitCalculator.plan(info: info, budget: budget, choices: LoadChoices(layering: "exact"))
        expectEqual(plan.verdict, .tooBig)
        expect(plan.layoutID == "exact" && plan.notes.first?.contains("free there") == true, "\(plan.notes)")

        //The layering's variables go over the engine's, which go over the app's
        let vulkan = engine(backend: "vulkan") { $0.env = ["GGML_VK_VISIBLE_DEVICES": "0", "KEPT": "engine"] }
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 8192, gpuLayers: 41)
        var environment = EngineProcess.environment(engine: vulkan, options: options, base: ["PATH": "/bin", "KEPT": "app", "LLAMA_API_KEY": "stale"])
        expectEqual(environment, ["PATH": "/bin", "KEPT": "engine", "GGML_VK_VISIBLE_DEVICES": "0"])
        options.environment = capped.environment
        environment = EngineProcess.environment(engine: vulkan, options: options, base: ["PATH": "/bin", "KEPT": "app"])
        expectEqual(environment, ["PATH": "/bin", "KEPT": "engine", "GGML_VK_VISIBLE_DEVICES": "1", "EXTRA": "yes"])

        //A layering's arguments win over the engine's defaults for the same option
        let own = engine(backend: "vulkan", defaultArgs: ["--cache-ram", "0", "--threads", "4"])
        options.layoutArgs = ["--gpu-layers", "99", "--cache-ram", "512", "--threads", "6", "--spec-type", "none", "--parallel", "2"]
        options.threads = 8
        options.draftType = "draft-mtp"
        options.draftArgs = ["--spec-type", "draft-mtp"]
        let listed = EngineCapabilities.parse(help: "--spec-type none,draft-mtp   kinds\n-t, --threads N   threads\n-np, --parallel N   slots")
        let arguments = EngineArguments.build(engine: own, options: options, capabilities: listed)
        expectEqual(arguments, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "1", "--ctx-size", "8192",
                                "--gpu-layers", "99", "--cache-ram", "512", "--threads", "6", "--spec-type", "none", "--parallel", "2"])

        let intel = try intelEngine()
        let real = intel.budget(ramBytes: 64 * GIB, cards: [])
        var plain = real
        plain.tuning = [:]
        var dense = LoadChoices(layering: "tiered")
        expectEqual(FitCalculator.plan(info: llama8B, budget: real, choices: dense), FitCalculator.plan(info: llama8B, budget: plain))
        expect(FitCalculator.layouts(for: llama8B, budget: real).isEmpty && FitCalculator.layoutInUse(info: llama8B, budget: real, choices: dense) == nil)
        dense.layering = nil
        expectEqual(FitCalculator.plan(info: llama3B, budget: real, choices: dense), FitCalculator.plan(info: llama3B, budget: plain))
        var small = info
        var layout = GGUFLayout()
        layout.blockBytes = Array(repeating: 90 * MIB, count: 40)
        layout.expertBytes = Array(repeating: 60 * MIB, count: 40)
        layout.inputBytes = 100 * MIB
        layout.outputBytes = 100 * MIB
        layout.tensorCount = 1
        small.layout = layout
        small.fileBytes = layout.totalBytes
        expectEqual(FitCalculator.plan(info: small, budget: real).strategy, .allOnCard)
        let told = FitCalculator.plan(info: small, budget: real, choices: LoadChoices(layering: "processor-draft"))
        expect(told.layoutID == "processor-draft" && told.gpuLayers == 0)
        //Shared memory (Apple silicon) has no layerings, even if the file lists some
        var unified = MemoryBudget.unifiedMemory(ramBytes: 64 * GIB)
        unified.tuning = real.tuning
        expect(FitCalculator.layouts(for: info, budget: unified).isEmpty)
        expectEqual(FitCalculator.plan(info: info, budget: unified, choices: LoadChoices(layering: "tiered")).strategy, .allOnCard)
    }

    test("Settings: the layering choice is saved for a model, and older files load without it")
    {
        let file = temporaryFolder("layering").appendingPathComponent("settings.json")
        try Data("{\"perModel\": {\"a\": {\"contextLength\": 4096, \"drafting\": false}}}".utf8).write(to: file)
        let old = AppSettings.load(from: file)
        expectEqual(old.perModel["a"]?.drafting, false)
        expect(old.perModel["a"]?.layering == nil, "not chosen: Automatic")
        var settings = old
        settings.perModel["a"]?.chooseLayering("tiered")
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file).perModel["a"]?.layering, "tiered")
        expectEqual(AppSettings.load(from: file), settings)
    }

    test("Settings: the drafting choice is saved for a model, and older files load without it")
    {
        let file = temporaryFolder("drafting").appendingPathComponent("settings.json")
        try Data("{\"perModel\": {\"a\": {\"contextLength\": 4096, \"cpuExpertLayers\": 12}}}".utf8).write(to: file)
        let old = AppSettings.load(from: file)
        expectEqual(old.perModel["a"]?.contextLength, 4096)
        expect(old.perModel["a"]?.drafting == nil, "not chosen: used where the engine offers it")
        var settings = old
        settings.perModel["a"]?.drafting = false
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file).perModel["a"]?.drafting, false)
        expectEqual(AppSettings.load(from: file), settings)
    }

    test("Engine: keys a newer engine.json may carry are tolerated, and moeArgs are used when given")
    {
        let json = """
        {"id":"x","arch":"x86_64","backend":"vulkan","server":"bin/llama-server","somethingNew":{"a":[1,2]},"moeArgs":["--cpu-moe","--extra","1"],
         "gpu":{"vramMB":8176,"safeBudgetMB":7150,"device":"Vulkan0","name":"AMD Radeon Pro 5500M","future":true},"flashAttention":"unsupported","threads":8}
        """
        let manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(json.utf8))
        let newer = Engine(manifest: manifest, folder: URL(fileURLWithPath: "/tmp/e"))
        expect(newer.locksFlashAttention && !newer.flashAttention(choice: true))
        expectEqual(EngineArguments.flashAttentionArgument(engine: newer, choice: true), false, "said out loud, since no defaultArgs say it")
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 8192, gpuLayers: 41)
        options.cpuExpertLayers = 40
        options.blockCount = 40
        let arguments = EngineArguments.build(engine: newer, options: options)
        expect(arguments.contains("--extra"), "the engine's own way of keeping experts in memory is used")
        expectEqual(arguments.filter { $0 == "--cpu-moe" }.count, 1)
        expectEqual(newer.budget(ramBytes: 64 * GIB, cards: []).cardName, "AMD Radeon Pro 5500M")
    }

    test("Engine: the budget comes from the card found at run time, else from the engine")
    {
        let apple = [GraphicsCard(name: "Apple M5 Pro", memoryBytes: 18186 * MIB, unified: true, lowPower: false)]
        let metal = engine(backend: "metal").budget(ramBytes: 24 * GIB, cards: apple)
        expect(metal.unified)
        expectEqual(mib(metal.gpuBytes), 18186, "what Metal recommends")
        let greedy = [GraphicsCard(name: "Apple M5 Pro", memoryBytes: 24 * GIB, unified: true, lowPower: false)]
        expect(engine(backend: "metal").budget(ramBytes: 24 * GIB, cards: greedy).gpuBytes <= 18 * GIB, "never more than three quarters of memory")
        expectEqual(metal.workingRule, .standard)
        expect(engine(backend: "metal").budget(ramBytes: 24 * GIB, cards: []).unified)
        let vulkan = engine(backend: "vulkan") { $0.gpu = .init(vramMB: 16384) }
        let amd = [GraphicsCard(name: "AMD", memoryBytes: 8192 * MIB, unified: false, lowPower: false)]
        expectEqual(mib(vulkan.budget(ramBytes: 64 * GIB, cards: amd).gpuBytes), 8192 - 1024, "the real card is smaller than the engine thought")
        expect(engine(backend: "cpu").budget(ramBytes: 64 * GIB, cards: amd).processorOnly)
        expect(engine(backend: "vulkan").budget(ramBytes: 64 * GIB, cards: []).processorOnly, "a graphics engine with no card and no figure")
    }

    test("Engine: only options the engine's own help lists are passed")
    {
        let help = """
        ----- common params -----

        -h,    --help, --usage                  print usage and exit
        -t,    --threads N                      number of CPU threads to use during generation (default: -1)
        -c,    --ctx-size N                     size of the prompt context (default: 0, 0 = loaded from model)
        -fa,   --flash-attn                     enable Flash Attention (default: disabled)
        -ngl,  --gpu-layers, --n-gpu-layers N   number of layers to store in VRAM
        -np,   --parallel N                     number of server slots (default: -1, -1 = auto)
        --api-key KEY                           API key to use for authentication
        """
        let old = EngineCapabilities.parse(help: help)
        expect(old.flags.contains("--n-gpu-layers") && old.flags.contains("-ngl") && old.flags.contains("--usage"))
        expect(!old.flags.contains("N") && !old.flags.contains("--parallel N"))
        expect(!old.flashAttentionTakesValue && !old.supports("--jinja") && !old.supports("-lv") && !old.supportsExpertPlacement)
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 4096, gpuLayers: 10)
        options.flashAttention = true
        options.cpuExpertLayers = 4
        options.blockCount = 8
        let arguments = EngineArguments.build(engine: engine(), options: options, capabilities: old)
        expectEqual(arguments, ["--model", "/m.gguf", "--host", "127.0.0.1", "--port", "1", "--ctx-size", "4096", "--n-gpu-layers", "10",
                                "--flash-attn", "--parallel", "1"])
        expect(EngineCapabilities.unknown.supports("--jinja") && EngineCapabilities.unknown.supportsExpertPlacement)
        //A full context must be an error, never a silent shift
        let listed = EngineCapabilities.parse(help: help + "\n--context-shift, --no-context-shift     whether to use context shift (default: disabled)")
        expect(!old.supports("--no-context-shift") && !arguments.contains("--no-context-shift"), "not passed to an engine that does not list it")
        expect(EngineArguments.build(engine: engine(), options: options, capabilities: listed).contains("--no-context-shift"))
        var shifting = EngineManifest(id: "shift", arch: "arm64", backend: "metal", server: "llama-server")
        shifting.defaultArgs = ["--context-shift"]
        let shifted = EngineArguments.build(engine: Engine(manifest: shifting, folder: temporaryFolder("shift")), options: options, capabilities: listed)
        expect(shifted.contains("--context-shift") && !shifted.contains("--no-context-shift"), "the engine's own choice is not contradicted")
        //Only runs when the Homebrew engine is installed
        var manifest = EngineManifest(id: "brew", arch: "arm64", backend: "metal", server: "/opt/homebrew/bin/llama-server")
        manifest.defaultArgs = []
        let real = Engine(manifest: manifest, folder: temporaryFolder("brew"))
        if FileManager.default.isExecutableFile(atPath: real.serverURL.path)
        {
            let found = EngineProcess.probe(real)
            expect(found.failure == nil && found.supports("--n-cpu-moe") && found.supports("--cpu-moe") && found.supports("-lv") && found.supports("--no-context-shift") && found.supportsDraft("draft-mtp") && found.flashAttentionTakesValue,
                   "probe of the installed engine: \(found.failure ?? "") \(found.flags.count) options")
        }
    }

    test("Engine: the API key never appears on the command line, and the user's thread count beats the engine's")
    {
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 4096, gpuLayers: 10)
        options.apiKey = "secret-key"
        options.threads = 6
        let arguments = EngineArguments.build(engine: engine(defaultArgs: ["--threads", "12", "--api-key", "engine-key", "-ub", "256"]), options: options)
        expect(!arguments.contains("secret-key") && !arguments.contains("engine-key") && !arguments.contains("--api-key"))
        expectEqual(arguments.filter { $0 == "--threads" }.count, 1)
        expectEqual(arguments.firstIndex(of: "--threads").map { arguments[$0 + 1] }, "6")
        expect(arguments.suffix(2) == ["-ub", "256"], "anything else the engine asks for rides along")
        //Other programs see the model's name, not a path in the user's folder
        options.modelName = "Qwen3-8B, Q4_K_M"
        let named = EngineArguments.build(engine: engine(), options: options)
        expectEqual(named.firstIndex(of: "--alias").map { named[$0 + 1] }, "Qwen3-8B  Q4_K_M")
        expect(!arguments.contains("--alias"), "and nothing is added while the server is private")
        options.modelName = nil
        options.threads = nil
        let engineThreads = EngineArguments.build(engine: engine(defaultArgs: ["--threads", "12"]), options: options)
        expectEqual(engineThreads.firstIndex(of: "--threads").map { engineThreads[$0 + 1] }, "12")
        expect(EngineTuning.fastCores() >= 1 && EngineTuning.fastCores() <= ProcessInfo.processInfo.processorCount)
        expectEqual(EngineArguments.commandLine(engine: engine(), arguments: ["--model", "/a b/m.gguf"]), "/tmp/engine/bin/llama-server --model '/a b/m.gguf'")
    }

    test("Engine: when no engine fits, the message says what was found")
    {
        expect(EngineCatalogue.whyNone(among: [], arch: "x86_64").contains("x86_64"))
        let other = [engine(backend: "metal")]
        expect(EngineCatalogue.whyNone(among: other, arch: "x86_64").contains("another kind of Mac"))
        expect(EngineCatalogue.whyNone(among: other, arch: "arm64").contains("missing or cannot be run"))
    }

    test("Engine log: load steps, layers and memory are read from the engine's own lines")
    {
        var metal = EngineLogReport()
        let lines = """
        0.00.072.721 I srv    load_model: loading model '/m.gguf'
        0.00.266.764 I load_tensors: loading model tensors, this can take a while... (load_mode = mmap)
        0.00.305.468 I load_tensors: offloading output layer to GPU
        0.00.305.472 I load_tensors: offloaded 29/29 layers to GPU
        0.00.305.473 I load_tensors:   CPU_Mapped model buffer size =   243.43 MiB
        0.00.305.474 I load_tensors:  MTL0_Mapped model buffer size =  1050.43 MiB
        0.00.306.913 I llama_context: constructing llama_context
        0.00.326.066 I llama_kv_cache:       MTL0 KV buffer size =   896.00 MiB
        0.00.351.565 I llama_kv_cache: size =  896.00 MiB (  8192 cells,  28 layers,  1/1 seqs), K (f16):  448.00 MiB, V (f16):  448.00 MiB
        0.00.352.302 I resolve_fused_ops: Flash Attention enabled
        0.00.357.465 I sched_reserve:       MTL0 compute buffer size =    62.21 MiB
        0.00.357.467 I sched_reserve:        CPU compute buffer size =    16.01 MiB
        0.00.357.548 I cmn  common_init_: warming up the model with an empty run - please wait ... (--no-warmup to disable)
        """
        var steps: [EngineLogReport.Phase] = []
        for line in lines.split(separator: "\n")
        {
            metal.read(String(line))
            if steps.last != metal.phase { steps.append(metal.phase) }
        }
        expectEqual(steps, [.opening, .readingWeights, .preparingContext, .warmingUp])
        expectEqual(metal.layersOnCard, 29)
        expectEqual(metal.totalLayers, 29)
        expectEqual(mib(metal.cardBytes), 1050 + 896 + 62)
        expectEqual(mib(metal.hostBytes), 243 + 16)
        expectEqual(metal.flashAttention, true)
        expect(metal.problems.isEmpty, "\(metal.problems)")
        metal.read("0.00.390.011 I srv  llama_server: model loaded")
        expectEqual(metal.phase, .ready)

        //Real log lines for the 8B on the Intel Mac
        var vulkan = EngineLogReport()
        for line in ["load_tensors: offloaded 33/33 layers to GPU", "load_tensors:   CPU_Mapped model buffer size =   281.81 MiB",
                     "load_tensors:      Vulkan0 model buffer size =  4403.49 MiB", "llama_context: flash_attn            = disabled",
                     "llama_kv_cache:    Vulkan0 KV buffer size =  1024.00 MiB", "sched_reserve:    Vulkan0 compute buffer size =   564.01 MiB"]
        {
            vulkan.read(line)
        }
        expectEqual(mib(vulkan.cardBytes), 4403 + 1024 + 564)
        expectEqual(mib(vulkan.hostBytes), 281)
        expectEqual(vulkan.flashAttention, false)
        expect(!EngineLogReport().hasMemoryFigures)
    }

    test("Engine log: the tier, the recurrent state and every cache count, and a buffer that is shared or said twice counts once")
    {
        func report(_ lines: String) -> EngineLogReport
        {
            var report = EngineLogReport()
            for line in lines.split(separator: "\n") { report.read(String(line)) }
            return report
        }
        let model = """
        0.00.1 I load_tensors:          CPU model buffer size = 31064.00 MiB
        0.00.1 I load_tensors: MTL0_Private model buffer size =  2442.00 MiB
        0.00.2 I llama_context: constructing llama_context
        0.00.2 I llama_context:        CPU  output buffer size =     0.95 MiB
        0.00.2 I llama_kv_cache: MTL0_Private KV buffer size =    20.00 MiB
        0.00.2 I llama_kv_cache: size =   20.00 MiB (  1024 cells,  10 layers,  1/1 seqs), K (f16):   10.00 MiB, V (f16):   10.00 MiB
        0.00.2 I llama_memory_recurrent: MTL0_Private RS buffer size =    63.09 MiB
        0.00.2 I llama_memory_recurrent: size =   63.09 MiB (     1 cells,  41 layers,  1 seqs  0 rs_seq), R (f32):    2.72 MiB, S (f32):   60.00 MiB, P (f32):    0.38 MiB
        0.00.2 I llama_kv_cache: MTL0_Private KV buffer size =     5.00 MiB
        0.00.3 I tier_init: 40 of 40 layers have slots on the card, 53 in the first, 3978 MiB
        0.00.3 I sched_reserve: MTL0_Private compute buffer size =   535.62 MiB
        0.00.3 I sched_reserve:        CPU compute buffer size =    16.00 MiB
        """
        let plain = report(model)
        expectEqual(plain.buffers, ["CPU model": 31064 * MIB, "MTL0 model": 2442 * MIB, "MTL0 KV": 25 * MIB, "MTL0 RS": UInt64(63.09 * 1024 * 1024),
                                    "card tier": 3978 * MIB, "MTL0 compute": UInt64(535.62 * 1024 * 1024), "CPU compute": 16 * MIB])
        expectEqual(mib(plain.cardBytes), 7043)
        expectEqual(mib(plain.hostBytes), 31080)

        //The drafting context reuses the first buffer, so its size must not be added again
        let drafting = "\n0.00.4 I llama_context: constructing llama_context\n0.00.4 I llama_kv_cache: MTL0_Private KV buffer size = 2.00 MiB\n0.00.4 I llama_kv_cache: MTL0_Private KV buffer size = 1.00 MiB\n"
        let again = "0.00.5 I sched_reserve: MTL0_Private compute buffer size = 540.00 MiB\n"
        let shared = report(model + drafting + "0.00.4 I sched_new: sharing the compute buffers of the parent context\n" + again + again
                            + "0.00.6 I h_nextn_dev_alloc: MTL0_Private h_nextn buffer size = 2.00 MiB\n" + again)
        expectEqual(shared.buffers["MTL0 KV"], 28 * MIB)
        expectEqual(shared.buffers["MTL0 compute"], 540 * MIB, "one buffer, at its latest size")
        expectEqual(mib(shared.cardBytes), 2442 + 28 + 63 + 3978 + 540 + 2)
        //A buffer of its own is added once
        let apart = report(model + drafting + again + again)
        expectEqual(mib(apart.cardBytes), 7043 + 3 + 540)

        //Real drafting log from Apple silicon, 31 + 43 + under 1 MiB of caches
        let small = report("""
        0.00.059.328 I load_tensors:          CPU model buffer size =     0.25 MiB
        0.00.059.329 I load_tensors:         MTL0 model buffer size =    31.01 MiB
        0.00.063.091 I llama_context: constructing llama_context
        0.00.063.223 I llama_kv_cache:       MTL0 KV buffer size =     0.50 MiB
        0.00.063.254 I llama_memory_recurrent:       MTL0 RS buffer size =     0.20 MiB
        0.00.063.287 I llama_kv_cache:       MTL0 KV buffer size =     0.25 MiB
        0.00.065.350 I sched_reserve:       MTL0 compute buffer size =    43.61 MiB
        0.00.068.679 I llama_context: constructing llama_context
        0.00.068.811 I llama_kv_cache:       MTL0 KV buffer size =     0.50 MiB
        0.00.068.855 I llama_kv_cache:       MTL0 KV buffer size =     0.25 MiB
        0.00.069.041 I sched_new: sharing the compute buffers of the parent context
        0.00.069.766 I sched_reserve:       MTL0 compute buffer size =    43.61 MiB
        0.00.069.884 I h_nextn_dev_alloc:       MTL0 h_nextn buffer size =     2.00 MiB
        0.00.070.265 I sched_reserve:       MTL0 compute buffer size =    43.61 MiB
        0.00.230.480 I sched_reserve:       MTL0 compute buffer size =    43.62 MiB
        """)
        expectEqual(mib(small.cardBytes), 78, "the table's 75 and the 3 it listed as not accounted for")
        expect(small.problems.isEmpty && plain.problems.isEmpty)
        expect(!report("tier_init: 40 of 40 layers have slots on the card, 53 in the").hasMemoryFigures)
    }

    test("Engine failure: the engine's last lines are turned into a plain reason")
    {
        expect(EngineFailure.cause(log: "E srv  start: couldn't bind HTTP server socket, hostname: 127.0.0.1, port: 8642")?.contains("port") == true)
        expect(EngineFailure.cause(log: "ggml_metal_buffer_init: error: failed to allocate buffer, size = 109226.67 MiB")?.contains("ran out of memory") == true)
        expect(EngineFailure.cause(log: "llama_model_load: error loading model: tensor 'blk.3.attn_q.weight' data is not within the file bounds, model is corrupted or incomplete")?.contains("damaged") == true)
        let shader = "[mvk-error] VK_ERROR_INITIALIZATION_FAILED: Compute pipeline compile failed\nggml_vulkan: compute pipeline creation failed for top_k_mask_f32"
        expect(EngineFailure.cause(log: shader)?.contains("graphics card could not run this model") == true)
        expect(EngineFailure.cause(log: "error: invalid argument: --n-cpu-moe")?.contains("does not understand") == true)
        expect(EngineFailure.cause(log: "all fine here") == nil)
        let killed = EngineFailure.describe(reason: .uncaughtSignal, status: SIGKILL, whileLoading: true, log: "")
        expect(killed.contains("killed") && killed.contains("While loading"), killed)
        let aborted = EngineFailure.describe(reason: .uncaughtSignal, status: SIGABRT, whileLoading: false, log: shader)
        expect(aborted.contains("crashed (signal 6)") && aborted.contains("graphics card"), aborted)
        expect(EngineFailure.describe(reason: .exit, status: 1, whileLoading: true, log: "").contains("exit code 1"))
        expect(EngineFailure.cause(log: "dyld[1]: Library not loaded: @rpath/libllama.dylib")?.contains("library the engine needs") == true)
        expect(EngineFailure.cause(log: "llama_model_load: error loading model: error loading model architecture: unknown model architecture: 'qwen9'")?.contains("does not know this kind of model (qwen9)") == true)
        expect(EngineFailure.cause(log: "llama_model_load: error loading model: missing tensor 'blk.0.ffn_down_exps.weight'")?.contains("more recent file") == true)
        let odd = "0.00.100.000 I all good\n0.00.200.000 E srv  main: something failed in a new way\n0.00.300.000 I bye"
        expectEqual(EngineFailure.lastComplaint(log: odd), "srv main: something failed in a new way")
        expect(EngineFailure.describe(reason: .exit, status: 3, whileLoading: true, log: odd).hasSuffix("Its last message was: srv main: something failed in a new way"))
        expect(EngineFailure.lastComplaint(log: "nothing wrong\nat all") == nil)
    }

    test("Leftover engine: one whose app is still running is never stopped")
    {
        let folder = temporaryFolder("leftover")
        let pidFile = folder.appendingPathComponent("engine.pid")
        let fake = try sleeper()
        defer { if fake.isRunning { fake.terminate() } }
        let me = getpid()
        //This test process plays the app that owns the engine
        var record = EnginePidRecord(engine: fake.processIdentifier, engineStart: EnginePidRecord.startTime(of: fake.processIdentifier) ?? 0,
                                     owner: me, ownerStart: EnginePidRecord.startTime(of: me) ?? 0)
        try JSONEncoder().encode(record).write(to: pidFile)
        EngineProcess.stopLeftover(pidFile: pidFile)
        usleep(200_000)
        expect(fake.isRunning, "the engine of an app that is still open was stopped")
        expect(FileManager.default.fileExists(atPath: pidFile.path), "its note is left for its owner")

        //An old note has only a process id, so nothing is stopped
        try String(fake.processIdentifier).write(to: pidFile, atomically: true, encoding: .utf8)
        EngineProcess.stopLeftover(pidFile: pidFile)
        usleep(200_000)
        expect(fake.isRunning, "a bare process id was trusted")
        expect(!FileManager.default.fileExists(atPath: pidFile.path))

        //The process id was reused by something else (start time differs), so it must not be stopped
        let gone = try sleeper(0)
        gone.waitUntilExit()
        record.owner = gone.processIdentifier
        record.ownerStart = 1
        record.engineStart -= 100
        try JSONEncoder().encode(record).write(to: pidFile)
        EngineProcess.stopLeftover(pidFile: pidFile)
        usleep(200_000)
        expect(fake.isRunning, "a process that only shares the engine's old number was stopped")
        expect(!FileManager.default.fileExists(atPath: pidFile.path))
    }

    test("Leftover engine: one whose app has gone is stopped, even if it ignores a polite request")
    {
        let folder = temporaryFolder("orphan")
        let pidFile = folder.appendingPathComponent("engine.pid")
        let gone = try sleeper(0)
        gone.waitUntilExit()
        for script in ["exec sleep 30", "trap '' TERM; sleep 30 & wait; sleep 30"]
        {
            let orphan = Process()
            orphan.executableURL = URL(fileURLWithPath: "/bin/sh")
            orphan.arguments = ["-c", script]
            try orphan.run()
            usleep(150_000)
            let record = EnginePidRecord(engine: orphan.processIdentifier, engineStart: EnginePidRecord.startTime(of: orphan.processIdentifier) ?? 0,
                                         owner: gone.processIdentifier, ownerStart: 12345)
            try JSONEncoder().encode(record).write(to: pidFile)
            let before = Date()
            EngineProcess.stopLeftover(pidFile: pidFile)
            usleep(200_000)
            expect(!orphan.isRunning, "the orphan is still running: \(script)")
            expect(Date().timeIntervalSince(before) < 5)
            expect(!FileManager.default.fileExists(atPath: pidFile.path))
            if orphan.isRunning { kill(orphan.processIdentifier, SIGKILL) }
        }
    }

    await asyncTest("Engine process: start writes a note naming this app, stop ends the engine and removes it")
    {
        let folder = temporaryFolder("start")
        let pidFile = folder.appendingPathComponent("engine.pid")
        let fake = try scriptEngine(folder, script: "echo \"args: $@\"\necho \"key: $LLAMA_API_KEY\"\nexec sleep 30")
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: EngineProcess.freePort(), contextLength: 2048, gpuLayers: 0)
        options.apiKey = "test-key-123"
        let process = EngineProcess(engine: fake, options: options, pidFile: pidFile)
        try process.start()
        let pid = process.pid
        expect(process.isRunning && pid > 0)
        let record = EnginePidRecord.read(pidFile)
        expectEqual(record?.engine, pid)
        expectEqual(record?.owner, getpid())
        expect(EnginePidRecord.isRunning(pid: pid, startedAt: record?.engineStart ?? 0))
        for _ in 0..<100 where !process.recentLog.contains("key: ") { try await Task.sleep(nanoseconds: 50_000_000) } //A busy Mac starts it late
        expect(process.recentLog.contains("key: test-key-123"), "the key reaches the engine through its environment")
        expect(!process.recentLog.contains("args: ") || !process.tail(5).split(separator: "\n").first { $0.hasPrefix("args:") }!.contains("test-key-123"), "and not through its arguments")
        //A second copy of the app must leave this engine alone
        EngineProcess.stopLeftover(pidFile: pidFile)
        expect(process.isRunning)
        process.stop()
        await process.waitForExit()
        expect(!process.isRunning)
        expect(process.wasStopped)
        expect(!FileManager.default.fileExists(atPath: pidFile.path))
        expect(EnginePidRecord.startTime(of: pid) == nil || !EnginePidRecord.isRunning(pid: pid, startedAt: record?.engineStart ?? 0))
    }

    await asyncTest("Engine process: an engine that ignores a polite stop is killed by the watchdog")
    {
        let folder = temporaryFolder("stubborn")
        let fake = try scriptEngine(folder, script: "trap '' TERM\nwhile true; do sleep 1; done")
        let options = EngineArguments.Options(modelPath: "/m.gguf", port: EngineProcess.freePort(), contextLength: 2048, gpuLayers: 0)
        let process = EngineProcess(engine: fake, options: options, pidFile: folder.appendingPathComponent("engine.pid"))
        try process.start()
        try await Task.sleep(nanoseconds: 300_000_000)
        let started = Date()
        process.stop()
        while process.isRunning, Date().timeIntervalSince(started) < 8 { try await Task.sleep(nanoseconds: 100_000_000) }
        expect(!process.isRunning, "still running after \(Date().timeIntervalSince(started)) s")
        if process.isRunning { kill(process.pid, SIGKILL) }
    }

    await asyncTest("Engine process: an engine asked to stop can finish what it is saving after the app has let go of it")
    {
        //Like llama-server, a second signal ends it at once
        let folder = temporaryFolder("saves")
        let saved = folder.appendingPathComponent("saved")
        let fake = try scriptEngine(folder, script: """
        asked=0
        trap 'asked=$((asked + 1)); [ $asked = 2 ] && exit 1' TERM
        echo listening
        while [ $asked = 0 ]; do sleep 0.05; done
        for _ in 1 2 3 4 5 6 7 8 9 10; do echo closing; sleep 0.05; done
        echo done > "\(saved.path)"
        """)
        let options = EngineArguments.Options(modelPath: "/m.gguf", port: EngineProcess.freePort(), contextLength: 2048, gpuLayers: 0)
        var process: EngineProcess? = EngineProcess(engine: fake, options: options, pidFile: folder.appendingPathComponent("engine.pid"))
        weak var watched = process
        try process?.start()
        for _ in 0..<100 where process?.recentLog.contains("listening") != true { try await Task.sleep(nanoseconds: 50_000_000) } //A signal before this would end it at once
        process?.stop()
        process = nil
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: saved.path), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        expect(FileManager.default.fileExists(atPath: saved.path), "it was cut off before it saved")
        while watched != nil, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        expect(watched == nil, "the app still holds an engine that has gone")
    }

    await asyncTest("Engine process: an engine that gives up while loading is reported with its last lines")
    {
        let folder = temporaryFolder("early")
        let fake = try scriptEngine(folder, script: "echo 'llama_model_load: error loading model: tensor data is not within the file bounds'\nsleep 0.2\nexit 1")
        let options = EngineArguments.Options(modelPath: "/m.gguf", port: EngineProcess.freePort(), contextLength: 2048, gpuLayers: 0)
        let process = EngineProcess(engine: fake, options: options, pidFile: folder.appendingPathComponent("engine.pid"))
        try process.start()
        do
        {
            _ = try await process.waitUntilReady(timeout: 10)
            expect(false, "reported ready")
        }
        catch let error as EngineError
        {
            expect(error.localizedDescription.contains("stopped while loading") && error.localizedDescription.contains("damaged or incomplete"), error.localizedDescription)
            expect(error.log.contains("not within the file bounds"), "the engine's own lines come with it")
        }
        process.stop()

        let slow = try scriptEngine(temporaryFolder("killed"), script: "echo loading\nexec sleep 30")
        let victim = EngineProcess(engine: slow, options: options, pidFile: folder.appendingPathComponent("engine2.pid"))
        try victim.start()
        Task.detached
        {
            try? await Task.sleep(nanoseconds: 400_000_000)
            kill(victim.pid, SIGKILL)
        }
        do
        {
            _ = try await victim.waitUntilReady(timeout: 10)
            expect(false, "reported ready")
        }
        catch
        {
            expect(error.localizedDescription.contains("killed (signal 9)"), error.localizedDescription)
        }
        victim.stop()
    }

    await asyncTest("Engine process: another program answering on the port is not taken for the engine")
    {
        guard let squatter = StubServer(script: "stub_http.py", arguments: ["squatter"]) else
        {
            expect(false, "the stub did not start")
            return
        }
        defer { squatter.stop() }
        expect(!EngineProcess.portIsFree(squatter.port), "a port something is listening on is not free")
        let free = EngineProcess.freePort()
        expect(EngineProcess.portIsFree(free) && EngineProcess.portIsFree(free, host: "0.0.0.0"))
        expect(!EngineProcess.portIsFree(0) && !EngineProcess.portIsFree(70000))
        expect(EngineProcess.isListening(pid: squatter.process.processIdentifier, port: squatter.port), "the listening socket is found in the process that owns it")
        expect(!EngineProcess.isListening(pid: getpid(), port: squatter.port))

        //The 200 on /health comes from the other program, not our engine
        let folder = temporaryFolder("squat")
        let fake = try scriptEngine(folder, script: "exec sleep 30")
        let options = EngineArguments.Options(modelPath: "/models/ours.gguf", port: squatter.port, contextLength: 4096, gpuLayers: 0)
        let process = EngineProcess(engine: fake, options: options, pidFile: folder.appendingPathComponent("engine.pid"))
        try process.start()
        do
        {
            let props = try await process.waitUntilReady(timeout: 10)
            expect(false, "reported ready with \(props.modelPath)")
        }
        catch
        {
            expectEqual(error as? EngineError, .wrongServer(port: squatter.port))
        }
        process.stop()

        //Our engine cannot bind to the port and exits
        let quitter = try scriptEngine(temporaryFolder("bind"), script: "sleep 0.3\necho \"couldn't bind HTTP server socket\"\nexit 1")
        let second = EngineProcess(engine: quitter, options: options, pidFile: folder.appendingPathComponent("engine2.pid"))
        try second.start()
        do
        {
            _ = try await second.waitUntilReady(timeout: 10)
            expect(false, "reported ready")
        }
        catch
        {
            expectEqual(error as? EngineError, .portInUse(squatter.port))
        }
        second.stop()
        expect(EngineProcess.samePath("/a/b.gguf", "/a/b.gguf") && !EngineProcess.samePath("", "") && !EngineProcess.samePath("/a.gguf", "/b.gguf"))
    }

    test("Engine process: a program that cannot be started gives a reason, not a crash")
    {
        let folder = temporaryFolder("broken")
        let missing = Engine(manifest: EngineManifest(id: "m", arch: EngineCatalogue.currentArch, backend: "cpu", server: "nothing-here"), folder: folder)
        let options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: 2048, gpuLayers: 0)
        do
        {
            try EngineProcess(engine: missing, options: options, pidFile: folder.appendingPathComponent("engine.pid")).start()
            expect(false, "started a program that does not exist")
        }
        catch
        {
            expect(error.localizedDescription.contains("missing"), error.localizedDescription)
        }
        expect(EngineProcess.probe(missing).failure?.contains("missing") == true)

        //Marked runnable but not a program
        let junk = folder.appendingPathComponent("junk")
        try Data([0xCF, 0xFA, 0xED, 0xFE, 1, 2, 3, 4, 5, 6, 7, 8]).write(to: junk)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: junk.path)
        let broken = Engine(manifest: EngineManifest(id: "j", arch: EngineCatalogue.currentArch, backend: "cpu", server: "junk"), folder: folder)
        let probed = EngineProcess.probe(broken)
        expect(probed.failure != nil, "a junk program was taken for an engine")

        let dying = try scriptEngine(temporaryFolder("dying"), script: "echo 'dyld: Library not loaded: libllama.dylib' >&2\nkill -ABRT $$")
        let failure = EngineProcess.probe(dying).failure ?? ""
        expect(failure.contains("does not run on this Mac") && failure.contains("Library not loaded"), failure)
        //Help the app cannot read does not block an engine that runs
        let odd = try scriptEngine(temporaryFolder("odd"), script: "echo hello")
        expect(EngineProcess.probe(odd).failure == nil)
    }

    test("Settings: an unreadable settings file is kept aside, not replaced")
    {
        let folder = temporaryFolder("settings")
        let file = folder.appendingPathComponent("settings.json")
        try Data("{\"serverPort\": \"not a number\", \"temperature\": 0.2}".utf8).write(to: file)
        AppSettings.loadProblem = nil
        let loaded = AppSettings.load(from: file)
        expectEqual(loaded, AppSettings())
        expect(AppSettings.loadProblem?.contains("settings.broken.json") == true, AppSettings.loadProblem ?? "nil")
        let aside = folder.appendingPathComponent("settings.broken.json")
        expect((try? String(contentsOf: aside, encoding: .utf8))?.contains("not a number") == true, "the user's file is still there to mend")
        loaded.save(to: file)
        expect(FileManager.default.fileExists(atPath: aside.path))
        AppSettings.loadProblem = nil
        _ = AppSettings.load(from: folder.appendingPathComponent("none.json"))
        expect(AppSettings.loadProblem == nil)
        var settings = AppSettings()
        settings.serverAPIKey = "k"
        settings.threads = 6
        settings.perModel["a"] = ModelSettings(cpuExpertLayers: 12)
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file), settings)
        try Data("{\"serverPort\": 9000}".utf8).write(to: file)
        expectEqual(AppSettings.load(from: file).serverAPIKey, "")
        expectEqual(AppSettings.load(from: file).serverPort, 9000)
    }

    test("Settings: temperature and top-p may be unset, and older files still load")
    {
        let file = temporaryFolder("sampling").appendingPathComponent("settings.json")
        expect(AppSettings().temperature == nil && AppSettings().topP == nil, "nothing is chosen on a first launch")
        //Older files always held 0.7 and 0.95, so those count as not chosen
        try Data("{\"temperature\": 0.7, \"topP\": 0.95, \"serverPort\": 9000}".utf8).write(to: file)
        var old = AppSettings.load(from: file)
        expect(old.temperature == nil && old.topP == nil, "the old resting values are not a choice")
        expectEqual(old.serverPort, 9000)
        try Data("{\"temperature\": 0.2, \"topP\": 0.95}".utf8).write(to: file)
        old = AppSettings.load(from: file)
        expectEqual(old.temperature, 0.2)
        expect(old.topP == nil)
        //In a new file 0.7 is a real choice
        var chosen = AppSettings()
        chosen.temperature = 0.7
        chosen.save(to: file)
        let back = AppSettings.load(from: file)
        expectEqual(back.temperature, 0.7)
        expect(back.topP == nil)
        expectEqual(back, chosen)
        let sent = SamplingSettings.chosen(model: ModelSettings(), app: back)
        expectEqual(sent.temperature, 0.7)
        expect(sent.topP == nil)
        let nothing = SamplingSettings.chosen(model: ModelSettings(), app: AppSettings())
        expect(nothing.temperature == nil && nothing.topP == nil)
    }
}

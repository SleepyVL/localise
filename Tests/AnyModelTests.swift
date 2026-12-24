import Foundation

private let GB = MemoryBudget.GIGABYTE
private let MB = MemoryBudget.MEGABYTE

//The app's own starting choices
private func plan(_ info: GGUFInfo, _ mac: MadeUpMac, context: Int? = nil) throws -> LoadEstimate
{
    var choices = LoadChoices(contextLength: context)
    choices.flashAttention = !mac.intel
    return FitCalculator.plan(info: info, budget: try mac.budget(), preferredContext: AppSettings.PREFERRED_CONTEXT, choices: choices)
}

//As AppState puts them together
private func arguments(_ info: GGUFInfo, _ mac: MadeUpMac) throws -> String
{
    let (engine, known) = try mac.engine()
    let made = try plan(info, mac)
    var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: made.contextLength, gpuLayers: made.gpuLayers)
    EngineArguments.follow(made, options: &options)
    if let draft = engine.draft(for: info) { (options.draftType, options.draftArgs) = (draft.type, draft.args ?? []) }
    else { EngineArguments.draftFromDisk(info, options: &options) }
    return EngineArguments.build(engine: engine, options: options, capabilities: known).filter { !["-lv", "4", "--no-webui", "--jinja", "--no-context-shift"].contains($0) }.joined(separator: " ")
}

private func short(_ plan: LoadEstimate) -> String
{
    let sizes = [plan.weightsBytes, plan.contextBytes, plan.overheadBytes, plan.gpuBytes, plan.ramBytes, plan.keptBytes].map { String($0 / MB) }.joined(separator: " ")
    return "\(plan.strategy.rawValue) \(plan.verdict.rawValue) \(plan.contextLength) layers \(plan.gpuLayers) step \(plan.readingStep ?? 0) MiB \(sizes)"
}

//What the plan would really take, and whether another way would have been better
private func judge(_ model: MadeUpModel, _ plan: LoadEstimate, _ mac: MadeUpMac, _ budget: MemoryBudget, info: GGUFInfo) -> String
{
    let working = 400 * MB
    func real(_ context: Int) -> UInt64 { info.weightBytes + model.cacheBytes(context) + working + FitNumbers.HOST_OVERHEAD_BYTES }
    let onCard = info.weightBytes - (info.layout?.inputBytes ?? 0) + model.cacheBytes(4096) + working
    var words: [String] = []
    if plan.verdict != .tooBig
    {
        let kept = plan.strategy == .fromDisk ? info.sharedRead + plan.keptBytes : info.weightBytes - (budget.unified ? 0 : plan.gpuWeightsBytes)
        let cache = model.cacheBytes(plan.contextLength, step: plan.readingStep ?? 512)
        let needs = kept + (budget.unified || plan.strategy.nothingOnCard ? cache : 0) + working + FitNumbers.HOST_OVERHEAD_BYTES
        let limit = mac.gigabytes * GB / 100 * 78
        if needs > limit { words.append("WOULD SWAP: needs \(ByteText.string(needs))") }
        if !budget.unified, plan.strategy == .allOnCard, onCard > (mac.cards.last?.memoryBytes ?? 0) - 700 * MB { words.append("OVERFILLS THE CARD") }
    }
    let card = mac.cards.first { !$0.unified }.map { $0.memoryBytes - 1026 * MB } ?? 0
    let whole = mac.intel ? onCard < card : real(4096) < mac.cards[0].memoryBytes
    if whole, plan.strategy != .allOnCard { words.append("MISSED: all of it fits on the graphics chip") }
    if whole, plan.strategy == .allOnCard, plan.contextLength < min(16384, model.trained), mac.intel ? onCard + model.cacheBytes(16384) < card : real(16384) < mac.cards[0].memoryBytes
    {
        words.append("SHORT: 16,384 would fit")
    }
    if mac.intel, card == 0, plan.gpuLayers > 0 || budget.gpuBytes > 0 { words.append("WRONG: this Mac has no such card") }
    return words.isEmpty ? "ok" : words.joined(separator: ". ")
}

private func table() throws -> String
{
    var text = ""
    for model in MadeUpModel.all
    {
        let info = try model.info()
        text += "\n### \(model.name) (\(model.architecture), \(ByteText.string(info.weightBytes)))\n\n| Mac | Way | Context | Memory planned | On the card | Tokens/s guess | Verdict and words | Judged |\n| --- | --- | --- | --- | --- | --- | --- | --- |\n"
        for mac in MadeUpMac.all
        {
            let budget = try mac.budget()
            let plan = try plan(info, mac)
            let speed = MemorySpeed(chip: mac.chip)
            let runs = RunOutlook(plan, info: info, budget: budget, speed: speed)
            let way = plan.verdict == .tooBig ? "none" : plan.strategy.rawValue + (plan.strategy == .fromDisk ? ", \(ByteText.string(plan.keptBytes)) kept" : "")
            let rate = plan.verdict == .tooBig ? "" : String(format: "%.1f", RunOutlook.tokensPerSecond(plan, info: info, speed: speed))
            text += "| \(mac.name) | \(way) | \(plan.contextLength) | \(ByteText.string(plan.ramBytes)) | \(budget.unified ? "" : ByteText.string(plan.gpuBytes)) | \(rate) | \(runs.verdict.words). \(runs.reason) | \(judge(model, plan, mac, budget, info: info)) |\n"
        }
    }
    return text
}

func runAnyModelTests()
{
    test("Any model: Qwen4 35B A3B keeps the plan that was measured, on a 16 GB Mac with Apple silicon and on the 2019 MacBook Pro")
    {
        let info = try realModel(as: "qwen4exp")
        let air = MadeUpMac(name: "", gigabytes: 16, chip: "Apple M4", cards: [GraphicsCard(name: "Apple M4", memoryBytes: 12 * GB, unified: true, lowPower: false)])
        for (context, wanted) in [(nil, "fromDisk partlyOnCPU 16384 layers 0 step 2048 MiB 9033 1312 1088 11433 11433 6553"),
                                  (4096, "fromDisk partlyOnCPU 4096 layers 0 step 2048 MiB 9033 328 848 10209 10209 6553"),
                                  (8192, "fromDisk partlyOnCPU 8192 layers 0 step 2048 MiB 9033 656 928 10617 10617 6553"),
                                  (32768, "fromDisk partlyOnCPU 32768 layers 0 step 2048 MiB 7436 2624 1408 11468 11468 4956")] as [(Int?, String)]
        {
            expectEqual(short(try plan(info, air, context: context)), wanted, "Air at \(context ?? 0)")
        }
        expectEqual(try plan(info, air, context: 65536).verdict, .tooBig)
        expectEqual(try arguments(info, air), "--model /m.gguf --host 127.0.0.1 --port 1 --ctx-size 16384 --n-gpu-layers 0 --moe-disk-mib 6553 --no-repack --ubatch-size 2048"
                    + " --spec-type draft-mtp --spec-draft-n-vocab 100000 --spec-draft-n-max 2 --spec-draft-p-min 0.8 --parallel 1")
        expectEqual(try arguments(info, .intel(64, card: 8)), "--model /m.gguf --host 127.0.0.1 --port 1 --ctx-size 16384 --device none --gpu-layers 0 --spec-type draft-mtp --parallel 1 --flash-attn off --cache-ram 0")
        for (context, wanted) in [(nil, "processorPreferred partlyOnCPU 16384 layers 0 step 0 MiB 33555 463 1245 0 35263 0"),
                                  (8192, "processorPreferred partlyOnCPU 8192 layers 0 step 0 MiB 33555 263 867 0 34685 0"),
                                  (32768, "processorPreferred partlyOnCPU 32768 layers 0 step 0 MiB 33555 863 1803 0 36221 0"),
                                  (65536, "processorPreferred partlyOnCPU 65536 layers 0 step 0 MiB 33555 1663 2925 0 38143 0"),
                                  (131072, "processorPreferred partlyOnCPU 131072 layers 0 step 0 MiB 33555 3263 6301 0 43119 0")] as [(Int?, String)]
        {
            let made = try plan(info, .intel(64, card: 8), context: context)
            expectEqual(short(made), wanted, "Pro at \(context ?? 0)")
            expect(made.notes.first?.contains("Measured: 9 to 11 tokens a second") == true, "\(made.notes)")
        }
    }

    test("Any model: no plan would swap, overfill a card, miss a better way or count on a card that is not there")
    {
        for model in MadeUpModel.all
        {
            let info = try model.info()
            for mac in MadeUpMac.all
            {
                let budget = try mac.budget()
                let made = try plan(info, mac)
                let words = judge(model, made, mac, budget, info: info)
                //On a separate card the sums are high on purpose, until the engine has said what it really took
                expect(words == "ok" || (!budget.unified && words.hasPrefix("SHORT")), "\(model.name) on \(mac.name): \(words)")
                expect(!made.notes.contains { $0.contains("Measured") }, "\(made.notes)")
                if made.verdict == .tooBig { expect(made.advice.contains("maller"), "\(model.name) on \(mac.name): \(made.advice)") }
            }
        }
    }

    test("Any model: a file of the size that is suggested instead does run")
    {
        for model in MadeUpModel.all
        {
            let info = try model.info()
            for mac in MadeUpMac.all where try plan(info, mac).verdict == .tooBig
            {
                let budget = try mac.budget()
                let share = Double(SizeAdvice.largestFile(info: info, budget: budget).any) / Double(info.weightBytes)
                expect(share < 1.001, "\(model.name) on \(mac.name): a bigger file than the one that did not fit, \(share)")
                guard share > 0.1, var layout = info.layout else { continue }
                func less(_ bytes: UInt64) -> UInt64 { UInt64(Double(bytes) * share * 0.995) }
                (layout.blockBytes, layout.expertBytes) = (layout.blockBytes.map(less), layout.expertBytes.map(less))
                (layout.inputBytes, layout.outputBytes) = (less(layout.inputBytes), less(layout.outputBytes))
                var smaller = info
                (smaller.layout, smaller.fileBytes) = (layout, layout.totalBytes)
                expectEqual(try plan(smaller, mac).verdict != .tooBig, true, "\(model.name) on \(mac.name): \(ByteText.string(layout.totalBytes)) was suggested")
            }
        }
    }

    test("Any model: the cache is counted layer by layer, near what the engine sets aside")
    {
        for model in MadeUpModel.all
        {
            let info = try model.info()
            for context in [4096, 16384, 65536]
            {
                let (sum, real) = (Double(CacheShape.bytes(info, contextLength: context)), Double(model.cacheBytes(context)))
                expect(sum >= real * 0.99 && sum <= real * 1.35 + 40e6, "\(model.name) at \(context): \(sum / 1e6) MB for \(real / 1e6)")
            }
        }
    }

    test("Any model: a drafting block is only used when its weights are there and the engine can draft with that kind")
    {
        func drafts(_ change: (inout MadeUpModel) -> Void) throws -> Bool
        {
            var model = MadeUpModel.glmFlash
            model.draft = true
            change(&model)
            return try arguments(try model.info(), .apple("Apple M4", 16)).contains("draft-mtp")
        }
        expectEqual(try drafts { _ in }, true)
        expectEqual(try drafts { ($0.draft, $0.numbers) = (false, ["nextn_predict_layers": 1]) }, false, "named in the header, but not in the file")
        expectEqual(try drafts { $0.architecture = "olmoe" }, false, "the engine would not start")
    }

    test("Any model: experts in tensors the SSD mode does not read are not planned to stay on the SSD")
    {
        var model = MadeUpModel.gemma26
        model.expertNames = ["0"] //As the first Mixtral files, a tensor for each expert
        let info = try model.info()
        expectEqual(info.layout?.totalExpertBytes, 0)
        expectEqual(try plan(info, .apple("Apple M1", 8)).verdict, .tooBig)
        var layout = GGUFLayout()
        layout.add(name: "blk.0.ffn_up_exps.weight", bytes: 100)
        layout.add(name: "blk.0.ffn_up_chexps.weight", bytes: 10)
        expectEqual([layout.totalExpertBytes, layout.chunkExpertBytes], [110, 10])
    }

    test("Any model: after running out of memory the next plan asks for less, and in the end it gives up")
    {
        let info = try MadeUpModel.glmFlash.info()
        let mac = MadeUpMac.apple("Apple M2 Pro", 32)
        var known = info
        var asked: [UInt64] = []
        var ways: [String] = []
        for _ in 0..<20
        {
            let made = try plan(known, mac)
            if made.verdict == .tooBig { break }
            (asked, ways) = (asked + [made.asked], ways + ["\(made.way) \(made.contextLength)"])
            known.past.insert(PastRun(made, failure: .memory), at: 0)
        }
        expectEqual(ways.first, "allOnCard 16384")
        expect(ways.contains { $0.hasPrefix("fromDisk") }, "\(ways)")
        expect(ways.count < 12, "\(ways)")
        let after = try plan({ var one = info; one.past = [PastRun(try plan(info, mac), failure: .memory)]; return one }(), mac)
        expect(after.asked < asked[0] && after.notes.contains { $0.contains("ran out of memory") }, "\(after.notes)")
        //A length set by hand is kept until it has failed
        expectEqual(try plan(info, mac, context: 16384).contextLength, 16384)
        known.past = [PastRun(try plan(info, mac, context: 16384), failure: .memory)]
        let shorter = try plan(known, mac, context: 16384)
        expect(shorter.verdict != .tooBig && shorter.asked < asked[0])
    }

    test("Any model: a graphics error sends the model to the processor, on any Mac")
    {
        for mac in [MadeUpMac.apple("Apple M4", 16), .intel(64, card: 8)]
        {
            var info = try MadeUpModel.lfm8.info()
            let first = try plan(info, mac)
            expectEqual(first.strategy, .allOnCard)
            info.past = [PastRun(first, failure: .graphics)]
            let next = try plan(info, mac)
            expect(next.strategy.nothingOnCard && next.verdict != .tooBig, "\(next.strategy)")
            let words = try arguments(info, mac)
            expect(words.contains("--device none"), words)
        }
    }

    test("Any model: the engine's own memory figures correct the next plan")
    {
        var info = try MadeUpModel.gptOss("", blocks: 24, experts: 32).info()
        let mac = MadeUpMac.intel(128, card: 16)
        let first = try plan(info, mac)
        expectEqual([first.strategy.rawValue, "\(first.contextLength)"], ["allOnCard", "8192"])
        var report = EngineLogReport()
        report.buffers = ["Vulkan0 KV": 220 * MB, "Vulkan0 compute": 300 * MB, "CPU compute": 20 * MB, "Vulkan0 model": 9999 * MB]
        var runs = PastRuns()
        runs.opened(first, report: report, key: "a")
        info.past = runs.runs("a")
        let next = try plan(info, mac)
        expectEqual(next.contextLength, 16384, "it said it needs less than was thought")
        expectEqual(next.gpuBytes < (try mac.budget()).gpuBytes, true)
        report.buffers["Vulkan0 compute"] = 5000 * MB
        runs.opened(first, report: report, key: "a")
        info.past = runs.runs("a")
        expectEqual(try plan(info, mac).contextLength < 8192, true, "and more")
        expectEqual(runs.files["a"]?.count, 1, "the same way is only kept once")

        //Qwen4 has been measured, so nothing it says there changes the plan
        var qwen = try realModel(as: "qwen4exp")
        let air = MadeUpMac.apple("Apple M4", 16)
        let made = try plan(qwen, air)
        runs.opened(made, report: report, key: "b")
        qwen.past = runs.runs("b")
        expectEqual(short(try plan(qwen, air)), short(made))
    }

    test("Any model: speeds seen here are shown, and a card that is too full is noticed")
    {
        var info = try MadeUpModel.lfm8.info()
        let mac = MadeUpMac.intel(64, card: 8)
        let made = try plan(info, mac)
        var runs = PastRuns()
        runs.opened(made, report: EngineLogReport(), key: "a")
        runs.replied(made, tokens: 10, speed: 1, expected: 100, unified: false, key: "a")
        expect(runs.files["a"]?.first?.speed == nil, "too short to say")
        runs.replied(made, tokens: 200, speed: 40, expected: 100, unified: false, key: "a")
        info.past = runs.runs("a")
        let outlook = RunOutlook(made, info: info, budget: try mac.budget(), speed: MemorySpeed(chip: mac.chip))
        expect(outlook.reason.contains("about 40 tokens a second") && outlook.verdict == .well, outlook.reason)
        var full = PastRuns()
        full.opened(made, report: EngineLogReport(), key: "a")
        for _ in 0..<2 { full.replied(made, tokens: 200, speed: 0.8, expected: 100, unified: false, key: "a") }
        info.past = full.runs("a")
        let next = try plan(info, mac)
        expect(next.asked < made.asked || next.way != made.way, "\(next.way)")
        expect(next.notes.contains { $0.contains("slowed to a crawl") }, "\(next.notes)")
    }

    test("Any model: what is remembered survives a restart, and failures are forgotten in time")
    {
        let file = temporaryFolder("runs").appendingPathComponent("runs.json")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let made = try plan(try MadeUpModel.olmoe.info(), .apple("Apple M4", 16))
        var runs = PastRuns()
        let key = PastRuns.key(id: "lab/x/a.gguf", bytes: 5, mac: "Mac16,1", ramBytes: 16 * GB, engine: "metal b1")
        runs.opened(made, report: EngineLogReport(), key: key)
        runs.failed(made, .memory, key: key)
        runs.save(to: file)
        let read = PastRuns.load(from: file)
        expectEqual(read.runs(key).map(\.failure), [.memory, nil])
        expectEqual(read.runs(key, now: Date().addingTimeInterval(8 * 24 * 3600)).count, 1)
        expectEqual(read.runs(key.replacingOccurrences(of: "16 GB", with: "8 GB")).count, 0, "another Mac starts from nothing")
        var changed = read
        changed.forgetFailures(id: "lab/x/a.gguf")
        expectEqual(changed.runs(key).count, 1)
        for _ in 0..<20 { changed.failed(made, .memory, key: key) }
        expectEqual(changed.files[key]?.count, PastRuns.KEPT)
        try "not json".write(to: file, atomically: true, encoding: .utf8)
        expectEqual(PastRuns.load(from: file), PastRuns())
    }

    test("Any model: which failures another plan can get round")
    {
        expectEqual(EngineFailure.kind(log: "ggml_backend_metal_buffer_type_alloc_buffer: error: failed to allocate buffer, size = 9 MiB"), .memory)
        expectEqual(EngineFailure.kind(log: "error: Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)\ncommand buffer 0 failed with status 5"), .memory)
        expectEqual(EngineFailure.kind(log: "", killed: true), .memory)
        expectEqual(EngineFailure.kind(log: "vk::Device::createComputePipeline: ErrorInitializationFailed"), .graphics)
        expect(EngineFailure.kind(log: "error loading model: unknown model architecture: 'zebra9moe'") == nil, "no plan helps there")
        expect(EngineFailure.cause(log: "error loading model: unknown model architecture: 'zebra9moe'")?.contains("(zebra9moe)") == true)
    }

    test("Any model: opened though far too big, a dense model is read from its file and nothing is copied")
    {
        let words = try arguments(try MadeUpModel.llama70.info(), .apple("Apple M4", 16))
        expect(words.contains("--n-gpu-layers 0 --device none --no-repack"), words)
        let fits = try arguments(try MadeUpModel.lfm8.info(), .apple("Apple M4", 16))
        expect(!fits.contains("--no-repack") && fits.contains("--cache-ram"), fits)
        expectEqual(try arguments(try MadeUpModel.lfm8.info(), .apple("Apple M4 Max", 128)).contains("--cache-ram"), false, "there is room for the engine's own limit")
    }

    //Headers only: PLAN_FILES=<folder of .gguf files>
    if let folder = ProcessInfo.processInfo.environment["PLAN_FILES"]
    {
        test("Any model: real files are planned")
        {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder).sorted() where file.contains(".gguf")
            {
                var info = try GGUF.read(url: URL(fileURLWithPath: folder + "/" + file))
                (info.shortBy, info.fileBytes) = (0, info.layout?.totalBytes ?? 0)
                print("\(file): \(ByteText.string(info.weightBytes)), experts \(ByteText.string(info.layout?.totalExpertBytes ?? 0)), chat at 16,384 \(CacheShape.bytes(info, contextLength: 16384) / MB) MiB")
                for mac in MadeUpMac.all { print("   ", mac.name, short(try plan(info, mac))) }
            }
        }
    }

    if let file = ProcessInfo.processInfo.environment["PLAN_TABLE"]
    {
        test("Any model: the table of plans is written") { try table().write(toFile: file, atomically: true, encoding: .utf8) }
    }
}

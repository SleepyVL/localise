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
    (options.cpuExpertLayers, options.blockCount) = (made.cpuExpertLayers, info.blockCount)
    EngineArguments.follow(made, options: &options)
    if let draft = engine.draft(for: info) { (options.draftType, options.draftArgs) = (draft.type, draft.args ?? []) }
    else { EngineArguments.draftFromDisk(info, options: &options) }
    return EngineArguments.build(engine: engine, options: options, capabilities: known).joined(separator: " ")
        .replacingOccurrences(of: " --no-webui --jinja --no-context-shift", with: "").replacingOccurrences(of: " -lv 4", with: "")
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
        let limit = plan.strategy == .mostlyOnChip ? mac.gigabytes * GB - 8 * GB : mac.gigabytes * GB / 100 * 78
        if needs > limit { words.append("WOULD SWAP: needs \(ByteText.string(needs))") }
        if !budget.unified, plan.strategy == .allOnCard, onCard > (mac.cards.last?.memoryBytes ?? 0) - 700 * MB { words.append("OVERFILLS THE CARD") }
    }
    let card = mac.cards.first { !$0.unified }.map { $0.memoryBytes - 1026 * MB } ?? 0
    let whole = mac.intel ? onCard < card : real(4096) < mac.cards[0].memoryBytes
    //Sharing a little is preferred to a chat under 8,192 tokens
    if whole, plan.strategy != .allOnCard, plan.strategy != .mostlyOnChip || FitCalculator.estimate(info: info, contextLength: 8192, gpuLayers: 999, budget: budget).verdict != .tooBig { words.append("MISSED: all of it fits on the graphics chip") }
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
        //Measured before the 4 saved points of the open chat (251 MiB) were in the sums. They took 216 MiB of experts at 16,384 and 251 at 32,768
        let info = try realModel(as: "qwen4exp")
        let air = MadeUpMac(name: "", gigabytes: 16, chip: "Apple M4", cards: [GraphicsCard(name: "Apple M4", memoryBytes: 12 * GB, unified: true, lowPower: false)])
        for (context, wanted) in [(nil, "fromDisk partlyOnCPU 16384 layers 0 step 2048 MiB 8817 1312 1339 11468 11468 6337"),
                                  (4096, "fromDisk partlyOnCPU 4096 layers 0 step 2048 MiB 9033 328 1099 10460 10460 6553"),
                                  (8192, "fromDisk partlyOnCPU 8192 layers 0 step 2048 MiB 9033 656 1179 10868 10868 6553"),
                                  (32768, "fromDisk partlyOnCPU 32768 layers 0 step 2048 MiB 7185 2624 1659 11468 11468 4705")] as [(Int?, String)]
        {
            expectEqual(short(try plan(info, air, context: context)), wanted, "Air at \(context ?? 0)")
        }
        expectEqual(try plan(info, air, context: 65536).verdict, .tooBig)
        expectEqual(try arguments(info, air), "--model /m.gguf --host 127.0.0.1 --port 1 --ctx-size 16384 --n-gpu-layers 0 --moe-disk-mib 6337 --no-repack --ubatch-size 2048 --cache-ram 0 --ctx-checkpoints 4"
                    + " --spec-type draft-mtp --spec-draft-n-vocab 100000 --spec-draft-n-max 2 --spec-draft-p-min 0.8 --parallel 1")
        expectEqual(try arguments(info, .intel(64, card: 8)), "--model /m.gguf --host 127.0.0.1 --port 1 --ctx-size 16384 --device none --gpu-layers 0 --spec-type draft-mtp --parallel 1 --flash-attn off --cache-ram 0")
        for (context, wanted) in [(nil, "processorPreferred partlyOnCPU 16384 layers 0 step 0 MiB 33555 463 1496 0 35514 0"),
                                  (8192, "processorPreferred partlyOnCPU 8192 layers 0 step 0 MiB 33555 263 1118 0 34936 0"),
                                  (32768, "processorPreferred partlyOnCPU 32768 layers 0 step 0 MiB 33555 863 2054 0 36472 0"),
                                  (65536, "processorPreferred partlyOnCPU 65536 layers 0 step 0 MiB 33555 1663 3176 0 38394 0"),
                                  (131072, "processorPreferred partlyOnCPU 131072 layers 0 step 0 MiB 33555 3263 6552 0 43370 0")] as [(Int?, String)]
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
                if made.verdict == .tooBig { expect(made.advice.contains("maller") && (made.advice.contains("Opened anyway") || made.keptBytes > 0), "\(model.name) on \(mac.name): \(made.advice)") }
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
                guard share > 0.1 else { continue }
                let smaller = SizeAdvice.scaled(info, by: share * 0.995)
                expectEqual(try plan(smaller, mac).verdict != .tooBig, true, "\(model.name) on \(mac.name): \(ByteText.string(smaller.weightBytes)) was suggested")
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

    func reply(_ tokens: Int, _ speed: Double, error: String? = nil) -> ChatMessage
    {
        var message = ChatMessage(role: .assistant)
        message.stats = MessageStats(tokensPerSecond: speed, predictedTokens: tokens)
        message.error = error
        return message
    }

    //One press of Open: the tries go on until one works, or none is left
    func press(_ info: GGUFInfo, _ mac: MadeUpMac, _ runs: inout PastRuns, date: Date = Date(), context: Int? = nil, failure: PastRun.Failure = .memory,
               works: (LoadEstimate) -> Bool) throws -> [LoadEstimate]
    {
        var known = info
        (known.past, known.tried) = (runs.runs("a", now: date), [])
        var plans: [LoadEstimate] = []
        while plans.count < 5
        {
            let made = try plan(known, mac, context: context)
            if made.verdict == .tooBig { break }
            plans.append(made)
            if works(made)
            {
                for run in known.tried { runs.failed(run, key: "a") }
                runs.opened(made, report: EngineLogReport(), key: "a")
                return plans
            }
            known.tried.append(PastRun(made, failure: failure, date: date))
        }
        for run in known.tried { runs.failed(run, key: "a") }
        return plans
    }

    test("Any model: after running out of memory the next try asks for less")
    {
        let info = try MadeUpModel.glmFlash.info()
        let mac = MadeUpMac.apple("Apple M2 Pro", 32)
        var runs = PastRuns()
        let plans = try press(info, mac, &runs) { $0.strategy == .fromDisk }
        expectEqual(plans.first?.way, "allOnCard")
        expectEqual(plans.first?.contextLength, 16384)
        expectEqual(plans.last?.strategy, .fromDisk)
        expect(plans.last!.asked < plans[0].asked && plans.last!.notes.contains { $0.contains("ran out of memory") }, "\(plans.last!.notes)")
        for (before, after) in zip(plans, plans.dropFirst()) { expect(after.asked < before.asked, "\(after.way) asks \(after.asked / MB) after \(before.asked / MB)") }
        //A length set by hand is kept until it has failed
        var set = PastRuns()
        let shorter = try press(info, mac, &set, context: 16384) { $0.asked < plans[0].asked }
        expectEqual(shorter.first?.contextLength, 16384)
        expectEqual(shorter.count, 2)
    }

    test("Any model: a bad moment only changes where the next opening starts, never whether it opens")
    {
        for (model, mac) in [(MadeUpModel.lfm8, MadeUpMac.apple("Apple M4", 16)), (.glmFlash, .apple("Apple M2 Pro", 32)), (.qwen27, .apple("Apple M2 Pro", 32)),
                             (.gemma26, .apple("Apple M5 Pro", 24)), (.lfm8, .intel(64, card: 8))]
        {
            let info = try model.info()
            let usual = try plan(info, mac)
            var runs = PastRuns()
            for _ in 0..<5 { runs.opened(usual, report: EngineLogReport(), key: "a") }
            let now = Date()
            for click in 0..<4
            {
                let date = now.addingTimeInterval(Double(click) * 60)
                expectEqual(try press(info, mac, &runs, date: date) { _ in false }.isEmpty, false, "\(model.name): press \(click) tried nothing")
                var known = info
                known.past = runs.runs("a", now: date)
                let next = try plan(known, mac)
                expect(next.verdict != .tooBig, "\(model.name) on \(mac.name) after press \(click): \(next.notes)")
                expect(!next.notes.contains { $0.contains("did not work") }, "\(next.notes)")
            }
            expect(runs.files["a"]!.contains { $0.failure == nil }, "the run that worked is still known")
            var later = info
            later.past = runs.runs("a", now: now.addingTimeInterval(25 * 3600))
            expectEqual(short(try plan(later, mac)), short(usual), "a day later")
            //Working again clears it, and so does Open anyway
            var healed = runs
            healed.opened(usual, report: EngineLogReport(), key: "a")
            later.past = healed.runs("a", now: now)
            expectEqual(short(try plan(later, mac)), short(usual), "after it opened")
            runs.files["a | b"] = runs.files["a"]
            runs.forgetFailures(id: "a")
            expect(!runs.files["a | b"]!.contains { $0.failure != nil })
        }
    }

    test("Any model: one press of Open counts once, and a graphics error or a full card only the second time")
    {
        let info = try MadeUpModel.glmFlash.info()
        let made = try plan(info, .apple("Apple M2 Pro", 32))
        let now = Date()
        var smaller = made
        smaller.ramBytes -= GB
        var runs = PastRuns()
        for one in [made, smaller, made] { runs.failed(PastRun(one, failure: .memory, date: now), key: "a") }
        expectEqual(runs.files["a"]?.map(\.asked), [smaller.asked])
        runs.opened(smaller, report: EngineLogReport(), key: "a")
        expect(runs.runs("a").allSatisfy { $0.failure == nil }, "a success clears what failed at its size")
        runs.failed(PastRun(made, failure: .memory, date: now), key: "a")
        runs.opened(smaller, report: EngineLogReport(), key: "a")
        expectEqual(runs.runs("a").filter { $0.failure != nil }.count, 1, "but not what failed at a bigger one")

        for (plan, failure) in [(made, PastRun.Failure.graphics), (try plan(try MadeUpModel.lfm8.info(), .intel(64, card: 8)), .memory)]
        {
            var card = PastRuns()
            for _ in 0..<3 { card.failed(PastRun(plan, failure: failure, date: now), key: "a") }
            expect(card.runs("a").isEmpty, "\(failure) in one opening may be another program's doing")
            card.failed(PastRun(plan, failure: failure, date: now.addingTimeInterval(-60)), key: "a")
            expectEqual(card.runs("a").count, 2)
            expect(card.runs("a", now: now.addingTimeInterval(25 * 3600)).isEmpty)
        }
        expect(FreeMemory.bytes().map { $0 > 0 && $0 < ProcessInfo.processInfo.physicalMemory } == true)
    }

    test("Any model: a graphics error sends the model to the processor, on any Mac")
    {
        for mac in [MadeUpMac.apple("Apple M4", 16), .intel(64, card: 8)]
        {
            var info = try MadeUpModel.lfm8.info()
            let first = try plan(info, mac)
            expectEqual(first.strategy, .allOnCard)
            info.tried = [PastRun(first, failure: .graphics)]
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
        expectEqual(next.contextLength, 8192, "figures of one length say nothing about another")
        expect(next.gpuBytes < first.gpuBytes, "it said it needs less than was thought")
        expectEqual(next.gpuBytes < (try mac.budget()).gpuBytes, true)
        report.buffers["Vulkan0 compute"] = 5000 * MB
        runs.opened(first, report: report, key: "a")
        info.past = runs.runs("a")
        expectEqual(try plan(info, mac).contextLength < 8192, true, "and more")
        expectEqual(runs.files["a"]?.count, 1, "the same way at the same length is only kept once")

        //Qwen4 has been measured, so nothing it says there changes the plan
        var qwen = try realModel(as: "qwen4exp")
        let air = MadeUpMac.apple("Apple M4", 16)
        let made = try plan(qwen, air)
        runs.opened(made, report: report, key: "b")
        qwen.past = runs.runs("b")
        expectEqual(short(try plan(qwen, air)), short(made))
    }

    test("Any model: an error at the first reply adds up over openings, though the model opens each time")
    {
        for (mac, failure) in [(MadeUpMac.apple("Apple M4", 16), PastRun.Failure.graphics), (.intel(64, card: 8), .graphics), (.intel(64, card: 8), .memory)]
        {
            var info = try MadeUpModel.lfm8.info()
            let first = try plan(info, mac)
            var runs = PastRuns()
            for opening in 0..<2
            {
                runs.opened(first, report: EngineLogReport(), key: "a")
                info.past = runs.runs("a")
                expectEqual(short(try plan(info, mac)), short(first), "opening \(opening)")
                var failed = PastRun(first, failure: failure, date: Date().addingTimeInterval(Double(opening)))
                runs.replied(first, reply(40, 20, error: "Compute error."), expected: 20, key: "a") //Broke off after a few words
                failed.replying = true
                runs.failed(failed, key: "a")
            }
            info.past = runs.runs("a")
            let next = try plan(info, mac)
            expect(next.verdict != .tooBig && (failure == .graphics ? next.strategy.nothingOnCard : next.asked < first.asked || next.way != first.way), "\(next.way) \(next.contextLength)")
            runs.replied(first, reply(3, 20), expected: 20, key: "a")
            expect(runs.runs("a").allSatisfy { $0.failure == nil }, "a finished reply clears it")
        }
    }

    test("Any model: without experts and a little over the graphics chip's limit, most of it stays on the chip")
    {
        let mac = MadeUpMac.apple("Apple M4 Max", 48)
        let budget = try mac.budget()
        let full = try MadeUpModel.llama70.info()
        //The biggest file that still gets this way, so nothing may be counted twice after it has worked
        let sizes = (300...1000).reversed().map { Double($0) / 1000 }
        let info = try unwrap(sizes.lazy.map { SizeAdvice.scaled(full, by: $0) }.first { (try? plan($0, mac))?.strategy == .mostlyOnChip })
        let made = try plan(info, mac)
        let rest = made.gpuBytes - made.gpuWeightsBytes - made.gpuContextBytes
        expect(made.copiedBytes == info.layout!.largestBytes && rest > made.copiedBytes + 256 * MB, "room for the tensor that is copied to the chip")
        expect(made.gpuBytes <= budget.gpuBytes && made.ramBytes <= budget.sharedLimitBytes && made.ramBytes > budget.gpuBytes, "\(made.gpuBytes / MB) \(made.ramBytes / MB)")
        let words = try arguments(info, mac)
        expect(words.contains("--no-repack") && words.contains("--cache-ram 0") && words.contains("--n-gpu-layers \(made.gpuLayers)"), words)

        var report = EngineLogReport()
        report.buffers = ["MTL0 compute": made.gpuWorkingBytes, "CPU compute": made.gpuWorkingBytes, "MTL0 KV": made.contextBytes]
        var runs = PastRuns()
        for opening in 0..<3
        {
            runs.opened(made, report: report, key: "a")
            var known = info
            known.past = runs.runs("a")
            expectEqual(short(try plan(known, mac)), short(made), "after opening \(opening)")
        }
        expectEqual(try plan(try MadeUpModel.glmFlash.info(), .apple("Apple M5 Pro", 24)).strategy, .fromDisk, "never with experts")
    }

    test("Any model: from the SSD the graphics chip reads the prompts only when that is switched on and the engine can")
    {
        let mac = MadeUpMac.apple("Apple M4", 16)
        var on = try mac.budget()
        on.chipReadsFrom = 64
        expectEqual(FitCalculator.plan(info: try MadeUpModel.glmFlash.info(), budget: on).chipReadsFrom, 0, "only kinds it was checked with")
        var pictures = on
        pictures.setAsideBytes = 900 * MB
        let seeing = FitCalculator.plan(info: try realModel(as: "qwen4exp"), budget: pictures)
        expect(seeing.chipReadsFrom == 0 && seeing.notes.contains { $0.contains("pictures switched off") }, "not with a picture reader")
        for info in [try realModel(as: "qwen4exp")]
        {
            let usual = try plan(info, mac)
            expect(usual.strategy == .fromDisk && usual.chipReadsFrom == 0, "not with an engine that does not list it")
            var budget = try mac.budget()
            budget.chipReadsFrom = 64
            var made = FitCalculator.plan(info: info, budget: budget, preferredContext: usual.contextLength)
            expectEqual(made.contextLength, usual.contextLength)
            expect(made.strategy == .fromDisk && made.chipReadsFrom == 64 && made.chipReadingBytes > 256 * MB, "\(made.chipReadingBytes / MB)")
            expect(made.ramBytes <= FitCalculator.diskRoom(budget).limit && made.keptBytes < usual.keptBytes, "\(made.keptBytes / MB) \(usual.keptBytes / MB)")

            var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: made.contextLength, gpuLayers: made.gpuLayers)
            EngineArguments.follow(made, options: &options)
            var able = EngineCapabilities()
            able.flags = ["--moe-disk-mib", "--moe-disk-gpu-from", "--cpu-moe", "--no-repack", "--device"]
            let engine = try mac.engine().engine
            let words = EngineArguments.build(engine: engine, options: options, capabilities: able).joined(separator: " ")
            expect(words.contains("--n-gpu-layers 99 --cpu-moe --moe-disk-gpu-from 64 --moe-disk-mib \(made.keptBytes / MB)") && !words.contains("--device"), words)
            able.flags.remove("--moe-disk-gpu-from")
            let older = EngineArguments.build(engine: engine, options: options, capabilities: able).joined(separator: " ")
            expect(older.contains("--n-gpu-layers 0") && !older.contains("gpu-from") && !older.contains("--cpu-moe"), older)

            //A message too short for the chip says nothing about it
            var runs = PastRuns()
            for opening in 0..<2
            {
                var failed = PastRun(made, failure: .graphics, date: Date().addingTimeInterval(Double(opening)))
                failed.replying = true
                runs.failed(failed, key: "a")
                var short = reply(40, 14)
                short.stats?.promptTokens = 63
                runs.replied(made, short, expected: 14, key: "a")
            }
            expectEqual(runs.runs("a").filter { $0.failure == .graphics }.count, 2)
            var long = reply(40, 14)
            long.stats?.promptTokens = 64
            runs.replied(made, long, expected: 14, key: "a")
            expect(runs.runs("a").isEmpty, "the chip has read this one")

            //Errors of the graphics chip leave the same way without it
            var known = info
            known.tried = [PastRun(made, failure: .graphics)]
            made = FitCalculator.plan(info: known, budget: budget)
            expect(made.verdict != .tooBig && made.chipReadsFrom == 0, made.way)

            //Where its memory is what is missing, the processor reads
            let lengths = stride(from: 32_768, through: 49_152, by: 1024).map { LoadChoices(contextLength: $0) }
            let without = try lengths.map { try FitCalculator.plan(info: info, budget: mac.budget(), choices: $0) }
            let with = lengths.map { FitCalculator.plan(info: info, budget: budget, choices: $0) }
            for (one, other) in zip(with, without) { expectEqual(one.verdict, other.verdict, "\(one.contextLength)") }
            expect(with.contains { $0.strategy == .fromDisk && $0.verdict != .tooBig && $0.chipReadsFrom == 0 }, "\(with.map(\.chipReadsFrom))")
        }
    }

    test("Any model: says when other apps hold the memory it needs, and when the engine went on without drafting")
    {
        let mac = MadeUpMac.apple("Apple M5 Pro", 24)
        let made = try plan(try MadeUpModel.lfm24.info(), mac)
        let budget = try mac.budget()
        expectEqual(made.strategy, .allOnCard)
        expect(made.crowdedNote(free: made.ramBytes - 1, budget: budget)?.contains("Closing other apps") == true)
        expect(made.crowdedNote(free: made.ramBytes, budget: budget) == nil && made.crowdedNote(free: nil, budget: budget) == nil)
        let disk = try plan(try MadeUpModel.glmFlash.info(), mac)
        expect(disk.strategy == .fromDisk && disk.crowdedNote(free: 0, budget: budget) == nil, "it fills its limit on purpose")
        var report = EngineLogReport()
        report.read("0.01.234.567 I srv  load_model: loading model '/m.gguf'")
        report.read("0.01.234.568 W srv  load_model: no drafting, the model runs in the ordinary way")
        expect(!report.draftingRefused && report.draftingMissing)
        report.read("0.02.345.678 W drafting: off, the ordinary path is used: no draft layers")
        expectEqual(report.draftingRefused, true)
    }

    test("Any model: asks before opening when other apps hold much of the memory it needs")
    {
        let mac = MadeUpMac.apple("Apple M5 Pro", 24)
        let made = try plan(try MadeUpModel.lfm24.info(), mac)
        let needed = made.ramBytes
        expect(made.verdict != .tooBig && needed > 8 * GB, "\(needed / MB)")
        expectEqual(made.shortage(free: needed - 8 * GB), MemoryShortage(needed: needed, free: needed - 8 * GB))
        expect(made.shortage(free: needed) == nil && made.shortage(free: nil) == nil)
        expect(made.shortage(free: needed - MemoryShortage.MARGIN) == nil, "a little is found by macOS itself")
        expect(made.shortage(free: needed - MemoryShortage.MARGIN - 1) != nil)
        let disk = try plan(try MadeUpModel.glmFlash.info(), mac)
        expect(disk.strategy == .fromDisk && disk.shortage(free: 0) == nil, "it gives memory back when others need it")
        let big = try plan(try MadeUpModel.llama70.info(), .apple("Apple M4", 16))
        expect(big.verdict == .tooBig && big.shortage(free: 0) == nil, "that question comes first")

        //On a card of its own only the normal memory counts
        let card = try plan(try MadeUpModel.lfm8.info(), .intel(64, card: 8))
        expect(card.strategy == .allOnCard && card.gpuBytes > card.ramBytes, "\(card.gpuBytes / MB) \(card.ramBytes / MB)")
        expect(card.shortage(free: card.ramBytes) == nil)
        let processor = try plan(try MadeUpModel.llama70.info(), .intel(64, card: 8))
        expect(processor.verdict != .tooBig && processor.shortage(free: 4 * GB)?.needed == processor.ramBytes, processor.way)
    }

    test("Any model: the question says how much is needed, how much is free and what helps")
    {
        var short = MemoryShortage(needed: 18_800_000_000, free: 9_100_000_000)
        expectEqual(short.words(name: "Qwen3.8 27B"), "Qwen3.8 27B needs about 18.8 GB of this Mac's memory, and about 9.1 GB is free right now.")
        short.closing = "LFM2 8B"
        expect(short.words(name: "Qwen3.8 27B").hasSuffix("about 9.1 GB will be free once LFM2 8B is closed."), short.words(name: "Qwen3.8 27B"))
        short.closing = "Qwen3.8 27B"
        expect(short.words(name: "Qwen3.8 27B").hasSuffix("once the copy open now is closed."), short.words(name: "Qwen3.8 27B"))
        expect(MemoryShortage.ADVICE.contains("Closing other apps") && MemoryShortage.ADVICE.contains("slow down"))
    }

    test("Any model: what closing the model in use gives back")
    {
        //The graphics chip holds the file while the model is used, and lets go of it after a few minutes
        expectEqual(FreeMemory.givenBack(plan: 14 * GB, footprint: 2 * GB, wired: 16 * GB), 14 * GB)
        expectEqual(FreeMemory.givenBack(plan: 14 * GB, footprint: 2 * GB, wired: 3 * GB), 5 * GB)
        expectEqual(FreeMemory.givenBack(plan: 14 * GB, footprint: 2 * GB, wired: 0), 2 * GB)
        let read = FreeMemory.read()
        expect(read.map { $0.wired > 0 && $0.free + $0.wired < ProcessInfo.processInfo.physicalMemory } == true)
    }

    test("Any model: speeds seen here are shown, and a card that is too full is noticed")
    {
        var info = try MadeUpModel.lfm8.info()
        let mac = MadeUpMac.intel(64, card: 8)
        let made = try plan(info, mac)
        var runs = PastRuns()
        runs.opened(made, report: EngineLogReport(), key: "a")
        runs.replied(made, reply(10, 1), expected: 100, key: "a")
        expect(runs.files["a"]?.first?.speed == nil, "too short to say")
        runs.replied(made, reply(200, 40), expected: 100, key: "a")
        info.past = runs.runs("a")
        let outlook = RunOutlook(made, info: info, budget: try mac.budget(), speed: MemorySpeed(chip: mac.chip))
        expect(outlook.reason.contains("about 40 tokens a second") && outlook.verdict == .well, outlook.reason)
        var full = PastRuns()
        for opening in [Date(), Date().addingTimeInterval(-60)]
        {
            full.opened(made, report: EngineLogReport(), key: "a")
            info.past = full.runs("a")
            expectEqual(short(try plan(info, mac)), short(made), "once can be another program")
            for _ in 0..<2 { full.replied(made, reply(200, 0.8), expected: 100, opening: opening, key: "a") }
        }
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
        var bigger = made
        bigger.ramBytes += GB
        runs.failed(PastRun(bigger, failure: .memory), key: key)
        runs.save(to: file)
        let read = PastRuns.load(from: file)
        expectEqual(read.runs(key).map(\.failure), [nil, .memory])
        expectEqual(read.runs(key, now: Date().addingTimeInterval(25 * 3600)).count, 1)
        expectEqual(read.runs(key.replacingOccurrences(of: "16 GB", with: "8 GB")).count, 0, "another Mac starts from nothing")
        var changed = read
        changed.forgetFailures(id: "lab/x/a.gguf")
        expectEqual(changed.runs(key).count, 1)
        for second in 0..<20 { changed.failed(PastRun(bigger, failure: .memory, date: Date().addingTimeInterval(Double(-second))), key: key) }
        expectEqual(changed.files[key]?.count, PastRuns.KEPT + 1, "and the run that worked is not pushed out")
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
        expectEqual(try arguments(try MadeUpModel.lfm8.info(), .apple("Apple M4 Max", 128)).contains("--cache-ram 2048"), true)
    }

    test("Any model: what the engine may keep besides the open chat fits in what the plan leaves")
    {
        for model in MadeUpModel.all + [MadeUpModel.lfm8]
        {
            let info = try model.info()
            for mac in MadeUpMac.all
            {
                let budget = try mac.budget()
                let made = try plan(info, mac)
                let name = "\(model.name) on \(mac.name)"
                let point = CacheShape.point(info, contextLength: made.contextLength)
                let words = try arguments(info, mac)
                expect(words.contains("--cache-ram \(mac.intel ? 0 : made.spareBytes / MB)"), "\(name): \(words)")
                if [.fromDisk, .mostlyOnChip].contains(made.strategy) || made.verdict == .tooBig { expectEqual(made.spareBytes, 0, name) }
                expect(made.spareBytes <= 2 * GB)
                expectEqual(made.savedPoints == nil, point == 0, name)
                let points = made.savedPoints ?? 0
                if point > 0
                {
                    expect(points >= FitNumbers.POINTS_LEAST && points <= 32, name)
                    expectEqual(words.contains("--ctx-checkpoints \(points)"), points < 32, "\(name): \(words)")
                }
                guard made.verdict != .tooBig else { continue }
                let more = UInt64(max(points - FitNumbers.POINTS_LEAST, 0)) * point
                let limit = made.strategy == .fromDisk ? FitCalculator.diskRoom(budget).limit : made.pool(budget).limit
                expect(made.ramBytes + more + made.spareBytes <= limit, "\(name): \(made.ramBytes / MB) + \(more / MB) + \(made.spareBytes / MB) of \(limit / MB)")
            }
        }
        //By hand: Gemma's 25 short layers of 8 heads, a key and a value of 256, 16 bits, for 1,024 tokens
        expectEqual(CacheShape.point(try MadeUpModel.gemma26.info(), contextLength: 16384) / MB, 25 * 8 * 512 * 2 * 1024 / MB)
        expectEqual(CacheShape.point(try MadeUpModel.glmFlash.info(), contextLength: 16384), 0)
        let qwen = CacheShape.point(try realModel(as: "qwen4exp"), contextLength: 16384) / MB
        expect(qwen >= 60 && qwen <= 80, "\(qwen)")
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
                for mac in MadeUpMac.all { print("   ", mac.name, short(try plan(info, mac)), try arguments(info, mac)) }
            }
        }
    }

    if let file = ProcessInfo.processInfo.environment["PLAN_TABLE"]
    {
        test("Any model: the table of plans is written") { try table().write(toFile: file, atomically: true, encoding: .utf8) }
    }
}

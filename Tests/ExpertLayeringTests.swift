import Foundation

private let MIB: UInt64 = 1024 * 1024
private let GIB: UInt64 = 1024 * 1024 * 1024
private let SECOND = "macos-x86_64-metal-tier"
private let CONTEXTS = [8192, 16384, 32768]

//Tensor names and sizes copied from the engine's log of loading Qwen4-35B-A3B
func realModel(as architecture: String) throws -> GGUFInfo
{
    var numbers = ["block_count": 41, "context_length": 1_048_576, "embedding_length": 2048, "attention.head_count": 16, "attention.head_count_kv": 2,
                   "attention.key_length": 256, "attention.value_length": 256, "expert_count": 256, "expert_used_count": 8, "nextn_predict_layers": 1,
                   "ssm.conv_kernel": 4, "ssm.state_size": 128, "ssm.group_count": 16, "ssm.inner_size": 4096, "full_attention_interval": 4,
                   "attention.indexer.key_length": 128].mapValues { GGUFValue.unsigned(UInt64($0)) }
    numbers["attention.recurrent_layers"] = .list((0..<41).map { $0 == 40 || $0 % 4 == 3 ? 0 : 1 })
    var metadata = Dictionary(uniqueKeysWithValues: numbers.map { (architecture + "." + $0.key, $0.value) })
    metadata["general.architecture"] = .string(architecture)
    var info = GGUF.pick(from: metadata)
    var layout = GGUFLayout()
    for line in try String(contentsOfFile: TestRun.testsFolder + "/qwen4-35b-a3b.tensors", encoding: .utf8).split(separator: "\n")
    {
        let words = line.split(separator: " ")
        layout.add(name: String(words[0]), bytes: UInt64(words[1])!)
    }
    info.layout = layout
    info.fileBytes = layout.totalBytes + 11 * MIB //The header and the vocabulary
    return info
}

//Both shipped Intel engines, the second with a stand-in program
private func engines(experimental: [String] = [], change: (inout EngineManifest) -> Void = { _ in }) throws -> (main: Engine, second: Engine, budget: MemoryBudget)
{
    let folder = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines")
    func manifest(_ id: String) throws -> EngineManifest
    {
        try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: folder.appendingPathComponent(id + "/engine.json")))
    }
    let main = Engine(manifest: try manifest("macos-x86_64-vulkan"), folder: folder.appendingPathComponent("macos-x86_64-vulkan"))
    var tier = try manifest(SECOND)
    tier.server = "/bin/sh" //Anything that can be run
    if !experimental.isEmpty { tier.expertArchitectures?.value?.experimental = Lenient(experimental) }
    change(&tier)
    let second = Engine(manifest: tier, folder: folder.appendingPathComponent(SECOND))
    let budget = main.budget(ramBytes: 64 * GIB, cards: [], pool: EnginePool(engines: [main, second], arch: "x86_64"))
    return (main, second, budget)
}

private func plan(_ info: GGUFInfo, _ budget: MemoryBudget, _ layering: String?, context: Int? = nil) -> LoadEstimate
{
    var choices = LoadChoices(contextLength: context, layering: layering)
    choices.flashAttention = false
    return FitCalculator.plan(info: info, budget: budget, choices: choices)
}

func runExpertLayeringTests()
{
    test("How it runs: on the 2019 MacBook Pro with both engines, Qwen4 35B A3B runs well unless it is shared with the card, and a plain 27B never does")
    {
        let found = try engines()
        let intel = MemorySpeed(chip: "Intel(R) Core(TM) i9-9980HK CPU @ 2.40GHz", model: MemorySpeed.MEASURED_ON)
        let info = try realModel(as: "qwen4exp")
        func runs(_ layering: String?, _ context: Int? = nil) -> RunOutlook
        {
            RunOutlook(plan(info, found.budget, layering, context: context), info: info, budget: found.budget, speed: intel)
        }
        expectEqual(runs(nil).verdict, .well)
        expect(runs(nil).reason.hasPrefix("It runs on the processor. Measured: 9 to 11"), runs(nil).reason)
        expect(runs(nil).reason.hasSuffix("on a 2019 MacBook Pro."), runs(nil).reason)
        let another = RunOutlook(plan(info, found.budget, nil), info: info, budget: found.budget, speed: MemorySpeed(chip: "Intel(R) Core(TM) i7", model: "iMac20,1"))
        expect(another.reason.hasSuffix("9 to 11 tokens a second on a 2019 MacBook Pro."), another.reason)
        expectEqual(runs("tiered", 32768).verdict, .well)
        expect(runs("tiered").reason.contains("24 to 26"), runs("tiered").reason)
        expectEqual(runs("card-shared").verdict, .slowly, "measured at 4.5 to 7.5")
        expect(runs("card-shared").reason.contains("share it"))
        for (layering, seen) in [(nil, 5.0...12), ("card-shared", 4.5...7.5), ("tiered", 8.0...40)] as [(String?, ClosedRange<Double>)]
        {
            let rate = RunOutlook.tokensPerSecond(plan(info, found.budget, layering), info: info, speed: intel)
            expect(seen.contains(rate), "\(layering ?? "automatic"): \(rate) a second")
        }
        expectEqual(RunOutlook(plan(info, found.budget, nil), info: info, budget: found.budget, speed: nil).verdict, .fits, "no engine, no word on speed")

        //Find models only knows the file size, and must get the same answer
        let picks = ModelPicks.choose(for: found.budget, speed: intel)
        expectEqual(picks.map(\.pick.name), ["Qwen4 35B A3B", "Qwen3.5 9B", "Gemma 4 31B"])
        expectEqual(picks.map(\.verdict), [.well, .well, .slowly])
        expectEqual(picks[0].runs, runs(nil), "the card and the row say the same")

        let alone = MemoryBudget.processorOnly(ramBytes: 64 * GIB)
        expectEqual(RunOutlook(plan(info, alone, nil), info: info, budget: alone, speed: intel).verdict, .well, "an engine with no figures of its own")
        expectEqual(ModelPicks.choose(for: alone, speed: intel).first?.runs, RunOutlook(plan(info, alone, nil), info: info, budget: alone, speed: intel))

        for gigabytes in [8.5, 10.5, 16.5, 28.0]
        {
            var plain = GGUFInfo()
            (plain.architecture, plain.blockCount, plain.contextLength, plain.embeddingLength) = ("qwen35", 64, 262_144, 5120)
            (plain.headCount, plain.headCountKV, plain.keyLength, plain.valueLength) = (24, 4, 128, 128)
            plain.fileBytes = UInt64(gigabytes * 1_000_000_000)
            for context in [nil, 4096]
            {
                expectEqual(RunOutlook(plan(plain, found.budget, nil, context: context), info: plain, budget: found.budget, speed: intel).verdict, .slowly, "a plain 27B of \(gigabytes) GB")
            }
        }
    }

    test("Expert models: a kind the engine lists as experimental is offered the layering, and told it is untested")
    {
        let info = try realModel(as: "newmoe")
        let found = try engines(experimental: ["newmoe"])
        let offered = FitCalculator.layouts(for: info, budget: found.budget)
        expectEqual(offered.map(\.id), ["tiered"])
        expectEqual(offered.first?.title, "Experts shared (untested)")
        expectEqual(offered.first?.standing, "Untested")
        expectEqual(offered.first?.speedLine, "Not tried with this kind of model yet", "another model's speed is not promised")
        expect(offered.first?.sentence.hasPrefix("It may fail or give wrong answers.") == true)
        let chosen = plan(info, found.budget, "tiered")
        expectEqual(chosen.companion?.engine.id, SECOND)
        expectEqual(chosen.strategy, .tiered)
        expectEqual(chosen.verdict, .partlyOnCPU, "\(chosen.notes)")
        let note = chosen.notes.first ?? ""
        expect(note.hasPrefix("Untested with this kind of model") && note.contains("estimate on the high side"), note)
        expect(!note.contains("Measured"), "another model's speed is not promised: \(note)")
        let own = plan(try realModel(as: "qwen4exp"), found.budget, "tiered")
        expectEqual(chosen.layering?.args, own.layering?.args)
        expectEqual(chosen.layering?.environment, own.layering?.environment)

        //Automatic must not change
        var without = found.budget
        without.expertTuning?.layouts = []
        expectEqual(plan(info, found.budget, nil), plan(info, without, nil))
        expect(plan(info, found.budget, nil).layoutID.isEmpty)
        expectEqual(EngineFailure.describe("It stopped.", layering: chosen.layering), "Experts shared, which is untested with this kind of model, failed. It stopped.")
        expect(EngineFailure.offersAutomatic(layering: chosen.layering, chosen: "tiered"))
        let long = plan(info, found.budget, "tiered", context: 131072)
        expect(long.verdict == .tooBig && long.notes.contains { $0.hasPrefix("Untested") }, "\(long.notes)")
    }

    test("Expert models: a kind the engine does not list is not offered it, and the reason is given")
    {
        let info = try realModel(as: "newmoe")
        let found = try engines()
        expect(FitCalculator.layouts(for: info, budget: found.budget).isEmpty)
        expectEqual(FitCalculator.withheld(for: info, budget: found.budget).map(\.reason), ["Experts shared has not been tried with this kind of model (newmoe)"])
        let saved = plan(info, found.budget, "tiered")
        expect(saved.layoutID.isEmpty && saved.companion == nil)
        expectEqual(saved.notes.last, "Automatic is used, because Experts shared has not been tried with this kind of model (newmoe).")
        //Missing or wrong keys mean nothing is supported
        for wrong in [nil, Lenient(nil), Lenient(EngineManifest.ExpertArchitectures(proven: Lenient(nil)))] as [Lenient<EngineManifest.ExpertArchitectures>?]
        {
            let silent = try engines { $0.expertArchitectures = wrong }
            expect(FitCalculator.layouts(for: info, budget: silent.budget).isEmpty)
        }
        let json = "{\"id\":\"x\",\"arch\":\"x86_64\",\"backend\":\"metal\",\"server\":\"s\",\"expertModels\":7,\"expertArchitectures\":{\"proven\":\"all\",\"experimental\":[\"a\"]}}"
        let odd = Engine(manifest: try JSONDecoder().decode(EngineManifest.self, from: Data(json.utf8)), folder: URL(fileURLWithPath: "/tmp"))
        expectEqual(odd.expertSupport, ExpertSupport(proven: [], experimental: ["a"]))
        let alone = found.main.budget(ramBytes: 64 * GIB, cards: [], pool: EnginePool(engines: [found.main], arch: "x86_64"))
        expect(FitCalculator.withheld(for: info, budget: alone).first?.reason.contains("which is not installed") == true)
        expectEqual(found.main.companionIDs, [SECOND])
    }

    test("Expert models: the measured model, a plain model and Apple silicon are as they were")
    {
        let found = try engines(experimental: ["newmoe", "plain", "qwen4exp"])
        var without = found.budget
        without.expertTuning = nil
        let measured = try realModel(as: "qwen4exp")
        expectEqual(FitCalculator.layouts(for: measured, budget: found.budget).map(\.title), ["Processor", "Card shared", "Experts shared (experimental)"])
        for layering in [nil, "processor-draft", "card-shared", "tiered"] as [String?]
        {
            expectEqual(plan(measured, found.budget, layering), plan(measured, without, layering))
        }
        //The two copies in engine.json should only differ in what was measured
        let own = found.main.manifest.architectures?.value?["qwen4exp"]?.value?.layouts?.value?.compactMap(\.value).first { $0.id == "tiered" }
        var copy = found.main.manifest.expertModels?.value?.layouts?.value?.first?.value
        expect(copy?.measured == nil && own?.measured != nil)
        copy?.measured = own?.measured
        expectEqual(copy, own)

        var plain = try realModel(as: "plain")
        plain.expertCount = 0
        expect(FitCalculator.layouts(for: plain, budget: found.budget).isEmpty && FitCalculator.withheld(for: plain, budget: found.budget).isEmpty)
        expectEqual(plan(plain, found.budget, "tiered"), plan(plain, without, nil))
        let other = try realModel(as: "newmoe")
        var shared = MemoryBudget.unifiedMemory(ramBytes: 64 * GIB)
        let before = plan(other, shared, "tiered")
        shared.expertTuning = found.budget.expertTuning
        expect(FitCalculator.layouts(for: other, budget: shared).isEmpty && FitCalculator.withheld(for: other, budget: shared).isEmpty)
        expectEqual(plan(other, shared, "tiered"), before)
    }

    test("Expert models: estimated card memory is never below what was measured for Qwen4-35B-A3B")
    {
        let found = try engines(experimental: ["newmoe"])
        guard let measured = found.second.tuning["qwen4exp"] else { expect(false, "no figures"); return }
        let info = try realModel(as: "newmoe")
        //From the engine's log, in MiB
        var split = found.budget
        split.expertTuning?.preferProcessor = false
        expectEqual(plan(info, split, "card").strategy, .expertsInMemory)
        let weights = FitCalculator.estimate(info: info, contextLength: 8192, gpuLayers: 42, budget: found.budget, cpuExpertLayers: 41, flashAttention: false).gpuWeightsBytes
        expectEqual(weights / MIB, 2480)

        var silent = info
        for key in ["attention.recurrent_layers", "full_attention_interval"] { silent.metadata["newmoe." + key] = nil }
        for (model, what) in [(info, "the whole header"), (silent, "a header that names no layers")]
        {
            var tiers: [UInt64] = []
            for context in CONTEXTS
            {
                let cache = ExpertEstimate.cacheBytesPerToken(model) * UInt64(context)
                let measuredCache = (measured.cacheBytesPerToken ?? 0) * UInt64(context)
                let working = ExpertEstimate.workingBytes(model, contextLength: context, flashAttention: false)
                expect(cache >= measuredCache, "\(what), cache at \(context): \(cache / MIB) MiB")
                expect(working >= measured.workingBytesByContext[context] ?? .max, "\(what), working memory at \(context): \(working / MIB) MiB")
                let made = plan(model, found.budget, "tiered", context: context)
                let known = plan(try realModel(as: "qwen4exp"), found.budget, "tiered", context: context)
                expect(made.gpuBytes - made.tierBytes >= known.gpuBytes - known.tierBytes, "\(what), all of it at \(context)")
                expect(made.tierBytes <= known.tierBytes, "\(what), tier at \(context): \(made.tierBytes / MIB) MiB, \(known.tierBytes / MIB) measured")
                expect(made.gpuBytes <= 7150 * MIB || made.verdict == .tooBig)
                tiers.append(made.tierBytes / MIB)
            }
            print("      tier with \(what): \(tiers) MiB at \(CONTEXTS)")
            expect(tiers[0] > 1000, "and still worth having: \(tiers)")
        }
        expect(ExpertEstimate.recurrentBytes(info) >= measured.cacheFixedBytes && ExpertEstimate.recurrentBytes(silent) >= measured.cacheFixedBytes)
        expect(ExpertEstimate.draftBytes(info) >= measured.draftCardBytes)

        let partly = try engines(experimental: ["newmoe"]) { $0.architectures?.value?["newmoe"] = Lenient(EngineManifest.Architecture(kvBytesPerContextToken: 50_000, contextFixedMB: 9)) }
        let mixed = plan(info, partly.budget, "tiered")
        expectEqual(mixed.gpuContextBytes, 50_000 * 8192 + 9 * MIB)
        expectEqual(mixed.gpuWorkingBytes, ExpertEstimate.workingBytes(info, contextLength: 8192, flashAttention: false))
    }

    test("Long contexts: a smaller reading step makes room for the experts, and never overfills the card")
    {
        let found = try engines(experimental: ["newmoe"])
        for name in ["qwen4exp", "newmoe"]
        {
            let info = try realModel(as: name)
            for context in [2048, 8192, 16384, 24000, 32768, 48000, 65536, 80000, 102_400, 120_000, 131_072, 200_000, 262_144]
            {
                let made = plan(info, found.budget, "tiered", context: context)
                if made.verdict == .tooBig { expect(made.tierBytes == 0 || name == "newmoe", "\(name) \(context)"); continue }
                expect(made.gpuBytes + FitNumbers.TIER_MARGIN_BYTES <= 7151 * MIB, "\(name) at \(context): \(made.gpuBytes / MIB) MiB")
                expect(made.tierBytes >= FitNumbers.TIER_MINIMUM_BYTES)
                var options = EngineArguments.Options(modelPath: "/m", port: 1, contextLength: context, gpuLayers: 42)
                EngineArguments.follow(made, options: &options)
                let given = options.layoutArgs?.firstIndex(of: "--ubatch-size").flatMap { Int(options.layoutArgs![$0 + 1]) }
                expectEqual(given, made.readingStep, "\(name) at \(context)")
            }
        }
        let own = try realModel(as: "qwen4exp")
        let sizes = [8192, 16384, 32768, 65536, 102_400, 131_072]
        let steps = sizes.map { plan(own, found.budget, "tiered", context: $0) }
        print("      tiers \(steps.map { $0.tierBytes / MIB }) at steps \(steps.map { $0.readingStep ?? 512 })")
        expect(steps.allSatisfy { $0.verdict != .tooBig }, "every one of them fits")
        expect(steps.allSatisfy { $0.readingStep == nil }, "its working memory hardly grows, so it always reads at the usual step")
        let growing = try engines
        {
            $0.architectures?.value?["qwen4exp"]?.value?.computeMBByContext = ["8192": 339, "16384": 620, "32768": 1180]
            $0.architectures?.value?["qwen4exp"]?.value?.computeMBByStep = ["256": ["32768": 603, "65536": 1172, "102400": 1821], "128": ["65536": 612, "102400": 944],
                                                                           "64": ["102400": 480, "131072": 614], "32": ["65536": 178, "131072": 350]]
        }
        let smaller = sizes.map { plan(own, growing.budget, "tiered", context: $0) }
        expectEqual(smaller.map { $0.readingStep ?? 512 }, [512, 512, 256, 128, 64, 32])
        expect(smaller.allSatisfy { $0.verdict != .tooBig })
        expect(steps[4].notes.contains(FitNumbers.LONG_CONTEXT_TEXT) && !steps[1].notes.contains(FitNumbers.LONG_CONTEXT_TEXT))
        var few = own //Hardly any experts to leave out, so a long context loses nothing
        few.layout?.expertBytes = own.layout!.expertBytes.map { $0 / 1000 }
        few.layout?.blockBytes = zip(own.layout!.blockBytes, own.layout!.expertBytes).map { $0 - $1 + $1 / 1000 }
        expect(![16384, 65536].contains { plan(few, found.budget, "tiered", context: $0).notes.contains(FitNumbers.LONG_CONTEXT_TEXT) })
        let beyond = plan(own, found.budget, "tiered", context: 262_144)
        expectEqual(beyond.verdict, .tooBig)
        expect(beyond.notes.contains { $0.hasPrefix("The longest context that fits with Experts shared is about 14") }, "\(beyond.notes)")
        let old = try engines { $0.architectures?.value?["qwen4exp"]?.value?.computeMBByContext = ["8192": 339, "16384": 620, "32768": 1180] }
        expectEqual(plan(own, old.budget, "tiered", context: 102_400).verdict, .tooBig)
        expectEqual(plan(own, old.budget, "tiered", context: 32768).readingStep, nil)
    }

    test("Expert models: a file that leaves something out is counted higher, or not offered the layering")
    {
        let found = try engines(experimental: ["newmoe"])
        let info = try realModel(as: "newmoe")
        let full = plan(info, found.budget, "tiered")
        //Weights of an unknown type might be on the card, so they count there
        var unsized = info
        unsized.fileBytes += 500 * MIB
        let less = plan(unsized, found.budget, "tiered")
        expectEqual((full.tierBytes - less.tierBytes) / MIB, 500)

        //With one figure per layer, the largest counts
        var each = info
        each.metadata["newmoe.attention.recurrent_layers"] = nil
        each.metadata["newmoe.attention.head_count_kv"] = .list((0..<41).map { $0 % 2 == 0 ? 0 : 4 })
        each.headCountKV = 0
        expectEqual(ExpertEstimate.attentionLayers(each), 20)
        expectEqual(ExpertEstimate.cacheBytesPerToken(each), 20 * (4 * 512 * 2 + 128 * 6))

        var changes: [(String, (inout GGUFInfo) -> Void)] = []
        changes.append(("list of weights", { $0.layout = nil }))
        changes.append(("no expert weights", { $0.layout?.expertBytes = Array(repeating: 0, count: 41) }))
        changes.append(("how big its layers are", { $0.headCount = 0; $0.metadata["newmoe.attention.head_count"] = nil }))
        for (reason, change) in changes
        {
            var broken = info
            change(&broken)
            expect(FitCalculator.layouts(for: broken, budget: found.budget).isEmpty, reason)
            let said = FitCalculator.withheld(for: broken, budget: found.budget).first?.reason ?? ""
            expect(said.contains(reason), said)
        }
        //Absurd numbers are too big, never a crash
        var absurd = info
        for key in ["ssm.conv_kernel", "ssm.state_size", "ssm.group_count", "ssm.inner_size", "attention.indexer.key_length", "kda.head_dim"] { absurd.metadata["newmoe." + key] = .unsigned(.max) }
        expectEqual(plan(absurd, found.budget, "tiered").verdict, .tooBig)
    }

    test("Expert models: drafting only where the file has the block and the engine drafts that kind")
    {
        let info = try realModel(as: "newmoe")
        let without = try engines(experimental: ["newmoe"])
        let companion = plan(info, without.budget, "tiered").companion
        expect(companion != nil && companion?.drafts(info, wanted: true) == false, "the file has the block, the engine says nothing of this kind")

        let draft = EngineManifest.Draft(type: "draft-mtp", args: ["--spec-type", "draft-mtp"], requiresMetadata: "newmoe.nextn_predict_layers")
        let with = try engines(experimental: ["newmoe"]) { $0.architectures?.value?["newmoe"] = Lenient(EngineManifest.Architecture(draft: draft)) }
        let drafted = plan(info, with.budget, "tiered")
        expect(drafted.companion?.drafts(info, wanted: true) == true && drafted.companion?.drafts(info, wanted: false) == false)
        expectEqual(plan(info, without.budget, "tiered").tierBytes - drafted.tierBytes, ExpertEstimate.draftBytes(info), "and its memory comes off the tier")
        var none = info
        none.metadata["newmoe.nextn_predict_layers"] = nil
        expect(plan(none, with.budget, "tiered").companion?.drafts(none, wanted: true) == false)
    }

    test("Expert models: per-layer lists are read from a file, and long or odd ones are only counted")
    {
        func text(_ value: String) -> Data { number(value.utf8.count, 8) + Data(value.utf8) }
        func number(_ value: Int, _ size: Int) -> Data { Data((0..<size).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
        func list(_ key: String, type: Int, count: Int, _ items: Data) -> Data { text(key) + number(9, 4) + number(type, 4) + number(count, 8) + items }
        var data = Data("GGUF".utf8) + number(3, 4) + number(0, 8) + number(5, 8)
        data += text("general.architecture") + number(8, 4) + text("m")
        data += list("m.bools", type: 7, count: 3, Data([1, 0, 1]))
        data += list("m.numbers", type: 5, count: 2, number(7, 4) + number(-1, 4))
        data += list("m.floats", type: 6, count: 2, Data(count: 8))
        data += list("m.long", type: 0, count: 5000, Data(count: 5000))
        let file = temporaryFolder("lists").appendingPathComponent("m.gguf")
        try data.write(to: file)
        let info = try GGUF.read(url: file)
        expectEqual(info.metadata["m.bools"], .list([1, 0, 1]))
        expectEqual(info.metadata["m.numbers"], .list([7, -1]))
        expectEqual(info.metadata["m.floats"], .array(count: 2))
        expectEqual(info.metadata["m.long"], .array(count: 5000))
    }
}

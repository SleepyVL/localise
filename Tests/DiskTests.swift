import Foundation

//Models bigger than the memory of a Mac with Apple silicon, run with their experts read from the SSD
func runDiskTests()
{
    let GB = MemoryBudget.GIGABYTE
    let MB = MemoryBudget.MEGABYTE

    func mac(_ gigabytes: UInt64, reads: Bool = true) -> MemoryBudget
    {
        var budget = MemoryBudget.unifiedMemory(ramBytes: gigabytes * GB, workingSetBytes: gigabytes * GB / 4 * 3, name: "Apple M4")
        budget.readsExperts = reads
        return budget
    }

    test("From the SSD: Qwen4 35B A3B is planned on a 16 GB Mac, and is still too big without the option")
    {
        let info = try realModel(as: "qwen4exp")
        let plan = FitCalculator.plan(info: info, budget: mac(16))
        expectEqual(plan.strategy, .fromDisk)
        expectEqual(plan.verdict, .partlyOnCPU)
        expectEqual(plan.contextLength, 8192)
        expectEqual(plan.gpuLayers, 0)
        expect(plan.gpuBytes <= 16 * GB / 100 * FitNumbers.DISK_SHARE_PERCENT, "leaves room for macOS: \(ByteText.string(plan.gpuBytes))")
        expect((4 * GB...7 * GB).contains(plan.keptBytes), "about what was measured: \(ByteText.string(plan.keptBytes))")
        expect(plan.keptBytes % MB == 0)
        expect(plan.fitsByDesign && plan.strategy.nothingOnCard)
        expect(plan.notes.first?.contains("never writes to it") == true)
        expect(!plan.notes.contains { $0.contains("not been measured") })
        expectEqual(FitCalculator.plan(info: info, budget: mac(16, reads: false)).verdict, .tooBig)
    }

    test("From the SSD: only when the model does not fit, and only for expert models")
    {
        let info = try realModel(as: "qwen4exp")
        expectEqual(FitCalculator.plan(info: info, budget: mac(64)).strategy, .allOnCard)
        var plain = info
        (plain.expertCount, plain.expertUsedCount) = (0, 0)
        expectEqual(FitCalculator.plan(info: plain, budget: mac(16)).verdict, .tooBig)
        let byHand = FitCalculator.plan(info: info, budget: mac(16), choices: LoadChoices(gpuLayers: 42))
        expectEqual(byHand.verdict, .tooBig, "layers set by hand are the user's choice")
        let other = FitCalculator.plan(info: try realModel(as: "othermoe"), budget: mac(16))
        expect(other.strategy == .fromDisk && other.notes.contains { $0.contains("not been measured") })
    }

    test("From the SSD: a Mac with too little memory is told so, with both figures")
    {
        let plan = FitCalculator.plan(info: try realModel(as: "qwen4exp"), budget: mac(8))
        expectEqual(plan.verdict, .tooBig)
        let runs = RunOutlook(plan, info: try realModel(as: "qwen4exp"), budget: mac(8), speed: MemorySpeed(chip: "Apple M2"))
        expectEqual(runs.verdict, .tooBig)
    }

    test("From the SSD: a longer chat keeps fewer experts, and is refused before too few are left")
    {
        let info = try realModel(as: "qwen4exp")
        var before = UInt64.max
        for context in [4096, 8192, 16384, 32768, 65536, 131072, 262144]
        {
            let plan = FitCalculator.plan(info: info, budget: mac(16), choices: LoadChoices(contextLength: context))
            if plan.verdict == .tooBig { expect(context > 16384, "\(context)"); continue }
            expect(plan.keptBytes <= before, "\(context)")
            expect(plan.keptBytes >= FitCalculator.layout(of: info).totalExpertBytes / FitNumbers.DISK_LEAST_PART - MB, "\(context)")
            before = plan.keptBytes
        }
        expectEqual(FitCalculator.plan(info: info, budget: mac(16), choices: LoadChoices(contextLength: 262144)).verdict, .tooBig)
        let wide = FitCalculator.plan(info: info, budget: mac(16), preferredContext: 262144)
        expect(wide.verdict != .tooBig && wide.contextLength < 262144 && wide.notes.last?.hasPrefix("Context reduced") == true)
    }

    test("From the SSD: the speed is judged from the experts that are missing")
    {
        let info = try realModel(as: "qwen4exp")
        let plan = FitCalculator.plan(info: info, budget: mac(16))
        let rate = RunOutlook.tokensPerSecond(plan, info: info, speed: MemorySpeed(chip: "Apple M4"))
        expect((8.5...12).contains(rate), "about 11 was measured on a MacBook Air M4: \(rate)")
        var fuller = plan
        fuller.keptBytes = plan.keptBytes * 2
        expect(RunOutlook.tokensPerSecond(fuller, info: info, speed: MemorySpeed(chip: "Apple M4")) > rate)
        let runs = RunOutlook(plan, info: info, budget: mac(16), speed: MemorySpeed(chip: "Apple M4"))
        expect(runs.reason.contains("read from the SSD"), runs.reason)
    }

    test("From the SSD: the engine is told what to keep, and nothing is copied or put on the graphics chip")
    {
        let folder = URL(fileURLWithPath: TestRun.testsFolder).deletingLastPathComponent().appendingPathComponent("Engines/macos-arm64-metal")
        let manifest = try JSONDecoder().decode(EngineManifest.self, from: Data(contentsOf: folder.appendingPathComponent("engine.json")))
        let engine = Engine(manifest: manifest, folder: folder)
        let known = EngineCapabilities.parse(help: "--moe-disk-mib N  keep\n--no-repack  no\n-ub, --ubatch-size N  step\n--threads N  t\n")
        let chip = GraphicsCard(name: "Apple M4", memoryBytes: 12 * GB, unified: true, lowPower: false)
        expect(engine.budget(ramBytes: 16 * GB, cards: [chip], capabilities: known).readsExperts)
        expect(!engine.budget(ramBytes: 16 * GB, cards: [chip], capabilities: .unknown).readsExperts, "not asked yet is a no")
        expect(!engine.budget(ramBytes: 16 * GB, cards: [chip], capabilities: EngineCapabilities.parse(help: "--threads N  t\n")).readsExperts)

        let plan = FitCalculator.plan(info: try realModel(as: "qwen4exp"), budget: mac(16))
        var options = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: plan.contextLength, gpuLayers: plan.gpuLayers)
        EngineArguments.follow(plan, options: &options)
        let line = EngineArguments.build(engine: engine, options: options, capabilities: known).joined(separator: " ")
        expect(line.contains("--n-gpu-layers 0"), line)
        expect(line.contains("--moe-disk-mib \(plan.keptBytes / MB) --no-repack --ubatch-size 2048"), line)
        let usual = FitCalculator.plan(info: try realModel(as: "qwen4exp"), budget: mac(64))
        var others = EngineArguments.Options(modelPath: "/m.gguf", port: 1, contextLength: usual.contextLength, gpuLayers: usual.gpuLayers)
        EngineArguments.follow(usual, options: &others)
        expect(!EngineArguments.build(engine: engine, options: others, capabilities: known).contains(EngineArguments.READ_EXPERTS))

        let drafts = EngineCapabilities.parse(help: "--moe-disk-mib N  keep\n--spec-type none,draft-mtp  drafting\n")
        var info = try realModel(as: "qwen4exp")
        info.metadata["qwen4exp.nextn_predict_layers"] = .unsigned(1)
        EngineArguments.draftFromDisk(info, options: &options)
        let drafted = EngineArguments.build(engine: engine, options: options, capabilities: drafts).joined(separator: " ")
        expect(drafted.contains("--spec-type draft-mtp --spec-draft-n-vocab 100000 --spec-draft-n-max 2 --spec-draft-p-min 0.8"), drafted)
        expect(!EngineArguments.build(engine: engine, options: options, capabilities: known).contains("--spec-type"))
        EngineArguments.draftFromDisk(info, options: &others)
        expect(others.draftType == nil, "only when experts are read from the SSD")
        expectEqual(EngineTuning.diskThreads(fast: 4, physical: 10), 8)
        expectEqual(EngineTuning.diskThreads(fast: 4, physical: 8), 6)
        expectEqual(EngineTuning.diskThreads(fast: 4, physical: 4), 4)
        expectEqual(EngineTuning.diskThreads(fast: 5, physical: 15), 8)
        expectEqual(EngineTuning.diskThreads(fast: 12, physical: 16), 12)
        expectEqual(EngineTuning.diskReaders(fast: 4, physical: 10), 8)
        expectEqual(EngineTuning.diskReaders(fast: 5, physical: 15), 13)
    }

    test("From the SSD: with a picture file there is still room, and without it if not")
    {
        let info = try realModel(as: "qwen4exp")
        var header = GGUFInfo()
        header.architecture = "clip"
        header.metadata["clip.has_vision_encoder"] = .bool(true)
        let reader = PictureReader(url: URL(fileURLWithPath: "/mmproj.gguf"), sizeBytes: 902_822_144, info: header)
        let plan = FitCalculator.plan(info: info, budget: mac(16), choices: LoadChoices(pictures: reader))
        expect(reader != nil)
        expectEqual(plan.strategy, .fromDisk)
        expect(plan.verdict != .tooBig && plan.gpuBytes <= 16 * GB / 100 * FitNumbers.DISK_SHARE_PERCENT)
        expect(plan.pictures != nil || plan.picturesLeftOut != nil)
    }

    test("From the SSD: Find models says it runs, and does not recommend it over a model that fits")
    {
        let pick = ModelPicks.qwen4
        let runs = ModelPicks.outlook(repo: pick.repo, fileName: "Qwen4-35B-A3B-UD-Q4_K_M.gguf", bytes: pick.bytes, budget: mac(16), speed: MemorySpeed(chip: "Apple M4"))
        expect(runs.verdict != .tooBig, runs.reason)
        expect(ModelPicks.choose(for: mac(16), speed: MemorySpeed(chip: "Apple M4")).allSatisfy { $0.pick != pick })
        let fit = DiscoverFit.fit(fileBytes: pick.bytes, info: try realModel(as: "qwen4exp"), budget: mac(16))
        expect(fit.canRun && fit.label == "Runs from the SSD", fit.label)
        expect(ModelPicks.outlook(repo: pick.repo, fileName: "Qwen4-35B-A3B-UD-Q4_K_M.gguf", bytes: pick.bytes, budget: mac(16, reads: false), speed: nil).verdict == .tooBig)
    }
}

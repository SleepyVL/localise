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

    if let file = ProcessInfo.processInfo.environment["PLAN_TABLE"]
    {
        test("Any model: the table of plans is written") { try table().write(toFile: file, atomically: true, encoding: .utf8) }
    }
}

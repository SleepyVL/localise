import Foundation

//What to do about a model that is too big, in plain words
enum SizeAdvice
{
    //Bits for each weight of the usual files, a little under what they really are
    static let KINDS: [(bits: Double, name: String)] = [(8.4, "Q8_0"), (6.5, "Q6_K"), (5.6, "Q5_K_M"), (4.8, "Q4_K_M"), (4.4, "Q4_K_S"), (3.8, "Q3_K_M"), (3.4, "Q3_K_S"), (2.9, "Q2_K")]
    static let ONE_SIZE: Set<String> = ["gpt-oss"] //Made in four bits, so a smaller file hardly exists
    static let SSD = 2.5e9 //Bytes a second, reading a file from one end to the other

    static func words(info: GGUFInfo, budget: MemoryBudget, preferredContext: Int, choices: LoadChoices, shown: LoadEstimate) -> String
    {
        //Something set by hand is in the way, and not the model
        if choices.contextLength != nil || choices.gpuLayers != nil || choices.cpuExpertLayers != nil || choices.layering != nil
        {
            var free = choices
            (free.contextLength, free.gpuLayers, free.cpuExpertLayers, free.layering) = (nil, nil, nil, nil)
            free.pictures = nil
            let plan = FitCalculator.plan(info: info, budget: budget, preferredContext: preferredContext, choices: free)
            if plan.verdict != .tooBig
            {
                let length = plan.contextLength.formatted(.number.locale(Locale(identifier: "en_GB")))
                return choices.contextLength ?? 0 > plan.contextLength ? "Let it remember less of the chat: with a context of \(length) tokens it fits." : "With everything on Auto it fits."
            }
        }
        var parts: [String] = []
        let readsAll = info.weightBytes > budget.ramLimitBytes
        if readsAll, !info.isMixtureOfExperts
        {
            let seconds = Double(info.weightBytes) / SSD
            parts.append("Opened anyway, it would read the whole file from the SSD for every word: \(seconds < 10 ? "\(max(Int(seconds.rounded()), 1))" : "\(Int((seconds / 5).rounded()) * 5)") seconds a word or more.")
        }
        else if readsAll, shown.strategy != .fromDisk { parts.append("Opened anyway, it would wait for the SSD at every word, and a reply could take many minutes.") }
        else if !readsAll, shown.strategy != .fromDisk { parts.append("Opened anyway, it would leave too little memory for macOS and your other apps, so the whole Mac could slow down.") }
        let (room, plain) = largestFile(info: info, budget: budget)
        let share = Double(room) / Double(max(info.weightBytes, 1))
        let small = ByteText.string(room)
        let oneSize = ONE_SIZE.contains(info.architecture)
        if !oneSize, let bits = info.bitsPerWeight, let kind = KINDS.first(where: { $0.bits <= bits * share })
        {
            parts.append("A smaller file of the same model would fit: look for one of up to \(small), such as \(kind.name).")
        }
        else if !oneSize, info.bitsPerWeight == nil, share > 0.6 { parts.append("A smaller file of the same model would fit: look for one of up to \(small).") }
        else { parts.append((oneSize ? "Its other files are about as big." : "Even the smallest file of this model would not fit well.") + " Choose a smaller model" + (plain > 500_000_000 ? ", of up to about \(ByteText.string(plain))." : ".")) }
        return parts.joined(separator: " ")
    }

    //The biggest file of this same model that would run with a short chat, and the biggest that fits in memory whole
    static func largestFile(info: GGUFInfo, budget: MemoryBudget) -> (any: UInt64, whole: UInt64)
    {
        let context = FitNumbers.CONTEXT_WORTH_HAVING
        let limit = budget.unified ? budget.gpuBytes : budget.ramLimitBytes
        let rest = CacheShape.bytes(info, contextLength: context) + FitCalculator.workingBytes(info, contextLength: context, flashAttention: budget.unified, rule: budget.workingRule)
            + FitCalculator.savedBytes(info, contextLength: context) + FitNumbers.HOST_OVERHEAD_BYTES + budget.setAsideBytes
        let room = Double(limit > rest ? limit - rest : 0)
        guard budget.unified else { return (UInt64(room), UInt64(room)) }
        //Not all of it has to be on the chip, or even in memory, so try sizes until one just runs
        let disk = budget.readsExperts && info.isMixtureOfExperts
        func fits(_ smaller: GGUFInfo) -> Bool
        {
            if disk { return FitCalculator.fromDisk(info: smaller, contextLength: context, budget: budget, flashAttention: true).verdict != .tooBig }
            return FitNumbers.SHARE_ON_APPLE && !info.isMixtureOfExperts && FitCalculator.mostlyOnChip(info: smaller, contextLength: context, budget: budget, flashAttention: true, drafting: false).verdict != .tooBig
        }
        var (runs, fails) = (0.0, 1.0)
        for _ in 0..<12
        {
            let middle = (runs + fails) / 2
            if fits(scaled(info, by: middle)) { runs = middle } else { fails = middle }
        }
        return (max(UInt64(room), UInt64(runs * Double(info.weightBytes))), UInt64(room))
    }

    //The same model in a smaller file
    static func scaled(_ info: GGUFInfo, by share: Double) -> GGUFInfo
    {
        func less(_ bytes: UInt64) -> UInt64 { UInt64(Double(bytes) * share) }
        var (layout, smaller) = (FitCalculator.layout(of: info), info)
        (layout.blockBytes, layout.expertBytes) = (layout.blockBytes.map(less), layout.expertBytes.map(less))
        (layout.inputBytes, layout.outputBytes) = (less(layout.inputBytes), less(layout.outputBytes))
        (layout.perLayerTableBytes, layout.chunkExpertBytes, layout.largestBytes) = (less(layout.perLayerTableBytes), less(layout.chunkExpertBytes), less(layout.largestBytes))
        (smaller.layout, smaller.fileBytes, smaller.past, smaller.tried) = (layout, layout.totalBytes, [], [])
        return smaller
    }
}

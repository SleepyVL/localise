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
        let disk = budget.unified && budget.readsExperts && info.isMixtureOfExperts
        let limit = budget.unified ? budget.gpuBytes : budget.ramLimitBytes
        let rest = CacheShape.bytes(info, contextLength: context) + FitCalculator.workingBytes(info, contextLength: context, flashAttention: budget.unified, rule: budget.workingRule)
            + FitNumbers.HOST_OVERHEAD_BYTES + budget.setAsideBytes
        let room = Double(limit > rest ? limit - rest : 0)
        guard disk else { return (UInt64(room), UInt64(room)) }
        //Only the shared part and a small part of the experts have to be in memory
        let (all, most) = FitCalculator.diskRoom(budget)
        let experts = Double(FitCalculator.layout(of: info).totalExpertBytes)
        let part = max(experts / Double(FitNumbers.DISK_LEAST_PART), 1)
        let free = max(Double(all) - Double(rest) - Double(FitNumbers.DISK_LEAST_BYTES) / 4, 0)
        let share = min(free / (Double(info.sharedRead) + part), Double(most) / part)
        return (max(UInt64(room), UInt64(min(share * Double(info.weightBytes), 1e15))), UInt64(room))
    }
}

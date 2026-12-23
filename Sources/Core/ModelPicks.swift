import Foundation

//The models that Find models suggests for this Mac

enum PickJob: String, CaseIterable
{
    case allRounder = "Best all-rounder"
    case quick = "Small and quick"
    case writer = "Careful writer"
}

struct ModelPick: Equatable, Identifiable
{
    var name: String
    var repo: String
    var file: String //The folder and name, with a split file as one
    var bytes: UInt64
    var pictureBytes: UInt64
    var pictureFile = "mmproj-BF16.gguf"
    var working: UInt64 = 1 //35B A3B is 3 of 35, and an ordinary model is 1 of 1
    var whole: UInt64 = 1

    var id: String { repo + "/" + file }
    var experts: Bool { working < whole }
    var readsPictures: Bool { pictureBytes > 0 }
    var totalBytes: UInt64 { bytes + pictureBytes }

    var tableBytes: UInt64 = 0 //A table of words that is looked up a line at a time

    //Enough of a header to plan with before the file is here, taking the experts as 8 of 256
    var architecture = ""
    var header: GGUFInfo
    {
        var info = GGUFInfo()
        (info.architecture, info.fileBytes, info.blockCount, info.contextLength) = (architecture, bytes, 40, FitCalculator.DEFAULT_PREFERRED_CONTEXT)
        (info.embeddingLength, info.headCount, info.headCountKV, info.keyLength, info.valueLength) = (2048, 16, 4, 128, 128)
        guard experts else { return info }
        (info.expertCount, info.expertUsedCount) = (256, 8)
        info.metadata[architecture + ".nextn_predict_layers"] = .unsigned(1)
        let part = 1.0 / 32
        let shared = (Double(working) / Double(whole) - part) / (1 - part)
        info.layout = GGUFLayout.even(fileBytes: bytes - min(tableBytes, bytes), blocks: info.blockCount, expertShare: (1 - shared) * Double(info.blockCount + 1) / Double(info.blockCount))
        info.layout?.perLayerTableBytes = min(tableBytes, bytes)
        return info
    }

    func matches(repo: String, fileName: String) -> Bool
    {
        let mine = (file as NSString).lastPathComponent
        let theirs = HuggingFace.splitPart(of: fileName).map { $0.base + ".gguf" } ?? fileName
        return isFrom(repo) && theirs == mine
    }

    func isFrom(_ repo: String) -> Bool { repo == self.repo || repo.hasPrefix(self.repo + "/") }
}

struct PickChoice: Equatable, Identifiable
{
    var job: PickJob
    var pick: ModelPick
    var runs: RunOutlook
    var onCard: Bool

    var id: String { job.rawValue }
    var verdict: RunVerdict { runs.verdict }

    var line: String
    {
        switch job
        {
        case .allRounder:
            return pick.bytes >= ModelPicks.STRONG_FROM ? "Strong at questions, writing and code. The right choice if you are not sure."
                : "Handles questions, writing and code. The right choice if you are not sure."
        case .quick:
            return verdict == .well && onCard ? "Answers fast and leaves room for your other apps. Weaker on hard questions."
                : "The lightest of these, so it leaves room for your other apps. Weaker on hard questions."
        case .writer:
            return "Good at longer writing" + (verdict == .slowly ? ". Takes its time on this Mac." : ", such as emails, stories and scripts.")
        }
    }
}

enum ModelPicks
{
    static let STRONG_FROM: UInt64 = 14_000_000_000

    static let qwen4 = ModelPick(name: "Qwen4 35B A3B", repo: "unsloth/Qwen4-35B-A3B-GGUF", file: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M.gguf",
                                 bytes: 35_184_587_040, pictureBytes: 902_822_144, working: 3, whole: 35, tableBytes: 11_520_000_000, architecture: "qwen4exp")
    static let qwen36 = ModelPick(name: "Qwen3.6 35B A3B", repo: "ggml-org/Qwen3.6-35B-A3B-GGUF", file: "Qwen3.6-35B-A3B-Q4_K_M.gguf",
                                  bytes: 20_542_732_576, pictureBytes: 902_822_144, pictureFile: "mmproj-Qwen3.6-35B-A3B-BF16.gguf", working: 3, whole: 35)
    static let gemma26 = ModelPick(name: "Gemma 4 26B A4B", repo: "ggml-org/gemma-4-26B-A4B-it-GGUF", file: "gemma-4-26B-A4B-it-Q4_0.gguf",
                                   bytes: 14_618_145_824, pictureBytes: 1_194_828_160, pictureFile: "mmproj-gemma-4-26B-A4B-it-BF16.gguf", working: 4, whole: 26)
    static let gemma31 = ModelPick(name: "Gemma 4 31B", repo: "unsloth/gemma-4-31B-it-GGUF", file: "gemma-4-31B-it-Q4_K_M.gguf",
                                   bytes: 18_323_733_440, pictureBytes: 1_200_726_496)
    static let gemma12 = ModelPick(name: "Gemma 4 12B", repo: "unsloth/gemma-4-12b-it-GGUF", file: "gemma-4-12b-it-Q4_K_M.gguf",
                                   bytes: 7_121_861_440, pictureBytes: 175_115_840)
    static let gemma4B = ModelPick(name: "Gemma 4 E4B", repo: "unsloth/gemma-4-E4B-it-GGUF", file: "gemma-4-E4B-it-Q4_K_M.gguf",
                                   bytes: 4_977_171_584, pictureBytes: 991_552_320)
    static let qwen9 = ModelPick(name: "Qwen3.5 9B", repo: "unsloth/Qwen3.5-9B-GGUF", file: "Qwen3.5-9B-Q4_K_M.gguf",
                                 bytes: 5_680_522_464, pictureBytes: 921_705_024)
    static let qwen4B = ModelPick(name: "Qwen3.5 4B", repo: "unsloth/Qwen3.5-4B-GGUF", file: "Qwen3.5-4B-Q4_K_M.gguf",
                                  bytes: 2_740_937_888, pictureBytes: 675_569_344)
    static let qwen2B = ModelPick(name: "Qwen3.5 2B", repo: "unsloth/Qwen3.5-2B-GGUF", file: "Qwen3.5-2B-Q4_K_M.gguf",
                                  bytes: 1_280_835_840, pictureBytes: 671_372_992)

    static let table: [PickJob: [ModelPick]] = [
        .allRounder: [qwen4, qwen36, gemma26, qwen9, qwen4B],
        .quick: [qwen9, qwen4B, qwen2B],
        .writer: [gemma31, gemma26, gemma12, gemma4B]]

    //speed is nil when there is no engine
    static func choose(for budget: MemoryBudget, speed: MemorySpeed?) -> [PickChoice]
    {
        let assumed = speed ?? .here
        var chosen: [PickChoice] = []
        for job in PickJob.allCases
        {
            let main = chosen.first?.pick
            let fitting = (table[job] ?? []).filter
            { pick in
                !chosen.contains { $0.pick == pick } && (job != .quick || pick.bytes <= (main?.bytes ?? .max) / 2) && plan(pick, budget) != nil
            }
            func well(_ pick: ModelPick) -> Bool { outlook(pick, budget, assumed)?.verdict == .well }
            func read(_ pick: ModelPick) -> UInt64 { pick.header.sharedRead + pick.header.expertsRead }
            let best: ModelPick?
            switch job
            {
            //A lighter model that runs well comes before a stronger one that is slow
            case .allRounder: best = fitting.first(where: well) ?? leastSlow(fitting)
            case .quick: best = fitting.first { well($0) && (plan($0, budget)?.strategy == .allOnCard || read($0) * 2 <= main.map(read) ?? .max) } ?? fitting.last
            case .writer: best = fitting.first { well($0) || bearable($0, budget) } ?? leastSlow(fitting)
            }
            if let best, let plan = plan(best, budget)
            {
                chosen.append(PickChoice(job: job, pick: best, runs: RunOutlook(plan, info: best.header, budget: budget, speed: speed), onCard: plan.strategy == .allOnCard))
            }
        }
        return chosen
    }

    //nil when it does not fit with its picture file
    static func plan(_ pick: ModelPick, _ budget: MemoryBudget) -> LoadEstimate?
    {
        if FitCalculator.quickVerdict(fileBytes: pick.totalBytes, budget: budget) == .tooBig { return nil }
        let plan = FitCalculator.plan(info: pick.header, budget: budget, preferredContext: FitCalculator.COMFORTABLE_CONTEXT)
        return plan.verdict == .tooBig ? nil : plan
    }

    private static func outlook(_ pick: ModelPick, _ budget: MemoryBudget, _ speed: MemorySpeed) -> RunOutlook?
    {
        plan(pick, budget).map { RunOutlook($0, info: pick.header, budget: budget, speed: speed) }
    }

    static func outlook(repo: String, fileName: String, bytes: UInt64, budget: MemoryBudget, speed: MemorySpeed?) -> RunOutlook
    {
        let (working, whole) = share(in: fileName) ?? share(in: repo) ?? (1, 1)
        var pick = table.values.flatMap { $0 }.first { $0.repo == repo }
            ?? ModelPick(name: fileName, repo: repo, file: fileName, bytes: bytes, pictureBytes: 0, working: working, whole: whole)
        pick.bytes = bytes
        var plan = FitCalculator.plan(info: pick.header, budget: budget, preferredContext: FitCalculator.COMFORTABLE_CONTEXT)
        let fit = DiscoverFit.fit(fileBytes: bytes, budget: budget)
        if !fit.canRun, plan.strategy != .fromDisk || plan.verdict == .tooBig { (plan.verdict, plan.notes) = (.tooBig, [fit.detail]) }
        return RunOutlook(plan, info: pick.header, budget: budget, speed: speed)
    }

    //"35B-A3B" means 3 of 35 parts, counted in tenths for "1.5B"
    private static func share(in name: String) -> (working: UInt64, whole: UInt64)?
    {
        guard let found = name.range(of: "[0-9.]+B-A[0-9.]+B", options: [.regularExpression, .caseInsensitive]) else { return nil }
        let parts = name[found].uppercased().components(separatedBy: "B-A").compactMap { Double($0.replacingOccurrences(of: "B", with: "")) }
        guard parts.count == 2, parts[1] > 0, parts[1] < parts[0], parts[0] < 100_000 else { return nil }
        return (UInt64(parts[1] * 10), UInt64(parts[0] * 10))
    }

    private static func bearable(_ pick: ModelPick, _ budget: MemoryBudget) -> Bool
    {
        budget.gpuBytes >= pick.bytes / 3
    }

    private static func leastSlow(_ picks: [ModelPick]) -> ModelPick?
    {
        picks.first { $0.experts } ?? picks.last
    }
}

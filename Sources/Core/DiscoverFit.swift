import Foundation

struct FileFit: Equatable
{
    var verdict: FitVerdict
    var label: String
    var detail: String
    var onProcessor = false
    var preferred = false //True when the processor is the faster choice for this model

    var canRun: Bool { verdict != .tooBig }
}

enum DiscoverFit
{
    //Judged against all the memory, as a model bigger than the graphics card can still run
    static func fit(fileBytes: UInt64, info: GGUFInfo? = nil, budget: MemoryBudget,
                    preferredContext: Int = FitCalculator.DEFAULT_PREFERRED_CONTEXT) -> FileFit
    {
        let noGraphics = budget.processorOnly
        var verdict = FitCalculator.quickVerdict(fileBytes: fileBytes, budget: budget)
        var experts = false
        var onProcessor = false
        var fromDisk = false
        var mostly = false
        if var info, !noGraphics
        {
            if fileBytes > 0 { info.fileBytes = fileBytes }
            let plan = FitCalculator.plan(info: info, budget: budget, preferredContext: preferredContext)
            verdict = plan.verdict
            experts = plan.strategy == .expertsInMemory
            onProcessor = plan.strategy == .processorPreferred
            fromDisk = plan.strategy == .fromDisk
            mostly = plan.strategy == .mostlyOnChip
        }

        let size = ByteText.string(fileBytes)
        switch verdict
        {
        case .tooBig:
            let spare = budget.unified ? budget.gpuBytes : budget.ramLimitBytes
            return FileFit(verdict: verdict, label: verdict.label,
                           detail: "This file is \(size) and this Mac can spare about \(ByteText.string(spare)) of memory for a model.")
        case .partlyOnCPU where noGraphics:
            //With no card the whole model runs on the processor
            return FileFit(verdict: verdict, label: "Runs on the processor",
                           detail: "On this Mac the whole model runs on the processor. That is slow for a large one.",
                           onProcessor: true)
        case .partlyOnCPU where onProcessor, .fitsOnGPU where onProcessor:
            return FileFit(verdict: verdict, label: "Runs on the processor", detail: info.map { FitCalculator.processorText($0, budget) } ?? FitNumbers.PROCESSOR_PREFERRED_TEXT,
                           onProcessor: true, preferred: true)
        case .partlyOnCPU where fromDisk:
            return FileFit(verdict: verdict, label: "Runs from the SSD",
                           detail: "This file is \(size), more than the \(ByteText.string(budget.gpuBytes)) of memory this Mac can give a model, so parts of it are read from the SSD as it goes. It works, but slower than a model that fits.")
        case .partlyOnCPU where mostly:
            return FileFit(verdict: verdict, label: "Mostly on the graphics chip",
                           detail: "This file is \(size). With a chat it needs more than the \(ByteText.string(budget.gpuBytes)) the graphics chip may use, so the processor does part of the work. It takes most of this Mac's memory.")
        case .partlyOnCPU where experts:
            return FileFit(verdict: verdict, label: verdict.label,
                           detail: "This file is \(size), more than the \(ByteText.string(budget.gpuBytes)) the graphics card can give. Its shared layers go on the graphics card and its expert weights stay in ordinary memory, so it runs, but slower than a model that fits.")
        case .partlyOnCPU:
            return FileFit(verdict: verdict, label: verdict.label,
                           detail: "This file is \(size), more than the \(ByteText.string(budget.gpuBytes)) the graphics card can give, so part of it stays in ordinary memory and runs on the processor. It works, but slower than a model that fits.")
        case .fitsOnGPU:
            return FileFit(verdict: verdict, label: verdict.label,
                           detail: budget.unified ? "This file is \(size), within the \(ByteText.string(budget.gpuBytes)) of shared memory this Mac can give a model."
                                                  : "This file is \(size), within the \(ByteText.string(budget.gpuBytes)) the graphics card can give.")
        }
    }

    static func room(_ budget: MemoryBudget) -> UInt64 { budget.unified ? budget.gpuBytes : budget.ramLimitBytes }

    static func budgetLine(_ budget: MemoryBudget) -> String
    {
        let room = "\(ByteText.string(room(budget))) of this Mac's \(PlainWords.mac(budget.ramBytes)) of memory"
        if budget.unified { return "Fit is checked against \(room)." }
        if budget.processorOnly
        {
            return "On this Mac models run on the processor. Fit is checked against \(room)."
        }
        return "Fit is checked against \(ByteText.string(budget.gpuBytes)) on the graphics card and \(room)."
    }
}

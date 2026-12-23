import Foundation

private let GIB = MemoryBudget.GIGABYTE

private let INTEL = MemorySpeed(chip: "Intel(R) Core(TM) i9-9880H CPU @ 2.30GHz")
private let BASE = MemorySpeed(chip: "Apple M3")
private let MAX = MemorySpeed(chip: "Apple M3 Max")

private func names(_ budget: MemoryBudget, _ speed: MemorySpeed) -> [String]
{
    ModelPicks.choose(for: budget, speed: speed).map { "\($0.pick.name)\($0.verdict == .well ? "" : ", slowly")" }
}

func runModelPickTests()
{
    print("Model picks")

    test("Apple silicon gets three that fit, larger ones on larger Macs, and is told when one is slow")
    {
        expectEqual(names(.unifiedMemory(ramBytes: 8 * GIB), BASE), ["Qwen3.5 4B", "Qwen3.5 2B"], "8 GB: nothing that fits is a careful writer")
        expectEqual(names(.unifiedMemory(ramBytes: 16 * GIB), BASE), ["Qwen3.5 9B", "Qwen3.5 4B", "Gemma 4 12B"], "16 GB")
        expectEqual(names(.unifiedMemory(ramBytes: 24 * GIB), BASE), ["Gemma 4 26B A4B", "Qwen3.5 9B", "Gemma 4 12B"], "24 GB")
        expectEqual(names(.unifiedMemory(ramBytes: 32 * GIB), BASE), ["Qwen3.6 35B A3B", "Qwen3.5 9B", "Gemma 4 31B, slowly"], "32 GB, the plainest chip")
        expectEqual(names(.unifiedMemory(ramBytes: 48 * GIB), MemorySpeed(chip: "Apple M4 Pro")), ["Qwen3.6 35B A3B", "Qwen3.5 9B", "Gemma 4 31B"], "48 GB Pro")
        for gigabytes: UInt64 in [64, 128, 512]
        {
            expectEqual(names(.unifiedMemory(ramBytes: gigabytes * GIB), MAX), ["Qwen4 35B A3B", "Qwen3.5 9B", "Gemma 4 31B"], "\(gigabytes) GB Max")
        }
    }

    test("each chip has the speed Apple states for it, and one nobody knows counts as the slowest of its class")
    {
        func stated(_ chip: String) -> Double { (MemorySpeed(chip: chip).memory / MemorySpeed.USABLE / 1e9).rounded() }
        expectEqual(["Apple M1", "Apple M2", "Apple M4", "Apple M5"].map(stated), [68, 100, 120, 153])
        expectEqual(["Apple M1 Pro", "Apple M3 Pro", "Apple M4 Pro", "Apple M5 Pro"].map(stated), [200, 150, 273, 307])
        expectEqual(["Apple M1 Max", "Apple M3 Max", "Apple M4 Max", "Apple M5 Max", "Apple M1 Ultra", "Apple M3 Ultra"].map(stated), [400, 300, 410, 460, 800, 819])
        expectEqual(["Apple M9", "Apple M9 Pro", "Apple M9 Max", "Apple M9 Ultra", "Apple M9 Extreme", "Apple A18 Pro", ""].map(stated), [68, 150, 300, 800, 68, 68, 68])
        expectEqual(stated("Intel(R) Core(TM) i9-9880H CPU @ 2.30GHz"), 40)
        expectEqual(MemorySpeed(chip: "", model: "MacBookPro16,1").placed("9 to 11 tokens a second on this Mac"), "9 to 11 tokens a second on this Mac")
        expectEqual(MemorySpeed(chip: "", model: "MacBookPro15,1").placed("9 to 11 tokens a second on this Mac"), "9 to 11 tokens a second on a similar Mac")
        expectEqual(RunOutlook.rate(in: "9 to 11 tokens a second on this Mac"), 10)
        expectEqual(RunOutlook.rate(in: "4.5 to 7.5 tokens a second on this Mac, and it can pause for seconds"), 6)
        expectEqual(RunOutlook.rate(in: "24 to 26 tokens a second on prose and 29 to 30 on code on this Mac"), 25)
        expectEqual(RunOutlook.rate(in: "12 tokens a second"), 12)
        expect(RunOutlook.rate(in: "about as fast as before") == nil)
    }

    test("an Intel Mac with an 8 GB card and less memory is given a lighter first model that runs well")
    {
        //Qwen4 needs 35 GB, and Qwen3.6 only fits in 32 by sharing with the card
        let budget = MemoryBudget.discrete(vramMB: 8192, ramBytes: 32 * GIB)
        expect(ModelPicks.plan(ModelPicks.qwen4, budget) == nil)
        let shared = ModelPicks.plan(ModelPicks.qwen36, budget)
        expectEqual(shared?.strategy, .expertsInMemory)
        if let shared
        {
            let runs = RunOutlook(shared, info: ModelPicks.qwen36.header, budget: budget, speed: INTEL)
            expectEqual(runs.verdict, .slowly, "\(RunOutlook.tokensPerSecond(shared, info: ModelPicks.qwen36.header, speed: INTEL)) a second")
            expect(runs.reason.contains("share it"), runs.reason)
        }
        expectEqual(names(budget, INTEL), ["Qwen3.5 9B", "Qwen3.5 4B", "Gemma 4 31B, slowly"], "32 GB")
        expectEqual(names(.discrete(vramMB: 8192, ramBytes: 16 * GIB), INTEL), ["Qwen3.5 9B", "Qwen3.5 4B", "Gemma 4 12B, slowly"], "16 GB")
    }

    test("a small card is never given a plain model it can hardly hold")
    {
        let small = ModelPicks.choose(for: .discrete(vramMB: 4096, ramBytes: 64 * GIB), speed: INTEL)
        expect(small.first { $0.job == .quick }?.onCard == true, "the small one fits on the card: \(small.map(\.pick.name))")
        expect(small.first { $0.job == .writer }?.pick != ModelPicks.gemma31, "31B with a sixth of it on the card is too slow to put forward")
    }

    test("on the processor alone a small model runs well, a large plain one is never put forward, and nothing is said to answer fast")
    {
        expectEqual(names(.processorOnly(ramBytes: 64 * GIB), INTEL), ["Qwen4 35B A3B", "Qwen3.5 2B", "Gemma 4 26B A4B"])
        expectEqual(names(.processorOnly(ramBytes: 8 * GIB), INTEL).prefix(2), ["Qwen3.5 4B", "Qwen3.5 2B"])
        for gigabytes: UInt64 in [8, 16, 24, 32, 64]
        {
            let picks = ModelPicks.choose(for: .processorOnly(ramBytes: gigabytes * GIB), speed: INTEL)
            expect(picks.allSatisfy { !$0.line.contains("fast") && !$0.runs.reason.contains("card") }, "\(gigabytes) GB")
            expect(picks.filter { $0.job != .writer }.allSatisfy { $0.verdict == .well }, "\(gigabytes) GB: \(picks.map(\.pick.name))")
        }
    }

    test("without an engine nothing is said about speed, only that it fits")
    {
        let picks = ModelPicks.choose(for: .processorOnly(ramBytes: 64 * GIB), speed: nil)
        expectEqual(picks.count, 3)
        expect(picks.allSatisfy { $0.verdict == .fits && !$0.line.contains("fast") && !$0.line.contains("time") }, "\(picks.map(\.line))")
        expectEqual(RunVerdict.fits.words, "Fits this Mac")
    }

    test("on any Mac: never too big, never the same one twice, one card a job, and a small one that is small")
    {
        var budgets: [MemoryBudget] = []
        for gigabytes: UInt64 in [0, 1, 2, 4, 8, 12, 16, 18, 24, 32, 36, 48, 64, 96, 128, 192]
        {
            budgets.append(.unifiedMemory(ramBytes: gigabytes * GIB))
            budgets.append(.unifiedMemory(ramBytes: gigabytes * GIB, workingSetBytes: gigabytes * GIB * 2 / 3))
            budgets.append(.processorOnly(ramBytes: gigabytes * GIB))
            for card in [1024, 1536, 2048, 4096, 6144, 8192, 16384] { budgets.append(.discrete(vramMB: card, ramBytes: gigabytes * GIB)) }
        }
        for (budget, speed) in budgets.flatMap({ budget in [INTEL, BASE, MAX].map { (budget, $0) } })
        {
            let picks = ModelPicks.choose(for: budget, speed: speed)
            let label = "\(budget.ramBytes / GIB) GB, \(budget.gpuBytes / GIB) for graphics, shared: \(budget.unified)"
            expect(picks.count <= 3, label)
            expectEqual(Set(picks.map(\.pick.id)).count, picks.count, "no model twice: \(label)")
            expectEqual(Set(picks.map(\.job)).count, picks.count, "no job twice: \(label)")
            for choice in picks
            {
                expect(DiscoverFit.fit(fileBytes: choice.pick.totalBytes, budget: budget).canRun, "\(choice.pick.name) is too big: \(label)")
                if choice.job == .quick { expect(choice.verdict == .well, "the quick one is not slow: \(label)") }
                if choice.job == .allRounder, choice.verdict != .well
                {
                    expect(!picks.contains { $0.job == .quick && ModelPicks.table[.allRounder]!.contains($0.pick) && $0.verdict == .well }, "a lighter first model runs well: \(label)")
                }
            }
            if let main = picks.first(where: { $0.job == .allRounder }), let quick = picks.first(where: { $0.job == .quick })
            {
                expect(quick.pick.bytes * 2 <= main.pick.bytes, "small beside the first: \(label)")
            }
        }
        expect(ModelPicks.choose(for: .unifiedMemory(ramBytes: 2 * GIB), speed: BASE).isEmpty, "a Mac with room for none of them is offered none")
    }

    test("every entry is a sound name, and is found again once it is on the Mac")
    {
        let all = ModelPicks.table.values.flatMap { $0 }
        for pick in all
        {
            expect(HuggingFace.isValidRepo(pick.repo), pick.repo)
            expect(pick.file.hasSuffix(".gguf") && HuggingFace.kind(ofPath: pick.file) == .model, pick.file)
            expect(HuggingFace.splitPart(of: (pick.file as NSString).lastPathComponent) == nil, "one name for all the parts: \(pick.file)")
            expect(pick.bytes > 1_000_000_000 && pick.readsPictures, pick.name)
        }
        expectEqual(Set(all.map(\.id)).count, Set(all.map(\.name)).count, "a name stands for one file")

        //Must match the id a listing gives the same file
        let listed = HuggingFace.modelFiles(from: [
            HFFile(path: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", size: 23_664_328_800),
            HFFile(path: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf", size: 11_520_258_240)])
        expectEqual(listed.first?.id, ModelPicks.qwen4.file)
        expectEqual(listed.first?.size, ModelPicks.qwen4.bytes)

        let pick = ModelPicks.qwen4
        expect(pick.matches(repo: pick.repo, fileName: "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"), "by its first part")
        expect(pick.matches(repo: pick.repo + "/UD-Q4_K_M", fileName: "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"), "in its own folder")
        expect(!pick.matches(repo: pick.repo, fileName: "Qwen4-35B-A3B-UD-Q8_K_XL.gguf"), "another size of it is another model")
        expect(!pick.matches(repo: "someone/Qwen4-35B-A3B-GGUF", fileName: "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"), "nor is another publisher's")
    }

    test("a listed file says how it would run, the same as its card, and never that one too big for this Mac runs")
    {
        func runs(_ file: String, _ gigabytes: Double, _ budget: MemoryBudget, _ speed: MemorySpeed? = INTEL, repo: String = "lab/x") -> RunVerdict
        {
            ModelPicks.outlook(repo: repo, fileName: file, bytes: UInt64(gigabytes * 1e9), budget: budget, speed: speed).verdict
        }
        let intel = MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GIB)
        expectEqual([runs("A-9B-Q4_K_M.gguf", 5.7, intel), runs("A-27B-Q4_K_M.gguf", 17, intel), runs("A-120B-Q8_0.gguf", 92, intel)], [.well, .slowly, .tooBig])
        let shared = MemoryBudget.unifiedMemory(ramBytes: 64 * GIB)
        expectEqual([runs("A-70B-Q4_K_M.gguf", 40, shared, BASE), runs("A-70B-A3B-Q4_K_M.gguf", 40, shared, BASE)], [.slowly, .well], "3 of 70 parts work on each word")
        expectEqual(runs("A-9B-Q4_K_M.gguf", 5.7, intel, nil), .fits)
        for budget in [intel, shared, .processorOnly(ramBytes: 64 * GIB)]
        {
            for choice in ModelPicks.choose(for: budget, speed: INTEL)
            {
                let listed = ModelPicks.outlook(repo: choice.pick.repo, fileName: (choice.pick.file as NSString).lastPathComponent, bytes: choice.pick.bytes, budget: budget, speed: INTEL)
                expectEqual(listed, choice.runs, choice.pick.name)
            }
        }
    }

    test("the rows of the downloads are called what the models are, and a picture file by its model")
    {
        expectEqual(PickDownloads.names([("lab/Atlas-9B-GGUF", "Atlas-9B-Q4_K_M.gguf"), ("lab/Atlas-9B-GGUF", "mmproj-BF16.gguf"), ("lab/Heron-4B-GGUF", "a/Heron-4B-Q8_0.gguf"),
                                         ("lab/Heron-4B-GGUF", "Heron-4B-Q4_K_M.gguf")]), ["Atlas 9B", "Atlas 9B, picture file", "Heron 4B Q8_0", "Heron 4B Q4_K_M"])
    }

    test("a card only ever takes away its own download and its own picture file")
    {
        let pick = ModelPicks.qwen9
        func row(_ file: String, _ state: DownloadState = .downloading, onDisk: Bool = true, byCard: Bool = true) -> ListedDownload
        {
            ListedDownload(repo: pick.repo, fileID: file, state: state, onDisk: onDisk, byCard: byCard)
        }
        let (mine, other, pictures) = (row(pick.file), row("Qwen3.5-9B-Q8_0.gguf"), row(pick.pictureFile))
        expect(PickDownloads.pictures(of: pick, in: [other, mine]) == nil, "another size is no picture file")
        expectEqual(PickDownloads.cancelled(pick, in: [other, mine], othersOnDisk: false), [1])
        expectEqual(PickDownloads.cancelled(pick, in: [mine, pictures], othersOnDisk: false), [0, 1])
        expectEqual(PickDownloads.cancelled(pick, in: [mine, pictures, other], othersOnDisk: false), [0], "the other size needs it")
        expectEqual(PickDownloads.cancelled(pick, in: [mine, pictures], othersOnDisk: true), [0])
        expectEqual(PickDownloads.cancelled(pick, in: [mine, row(pick.pictureFile, .finished)], othersOnDisk: false), [0])
        expectEqual(PickDownloads.cancelled(pick, in: [row("mmproj-F32.gguf"), mine], othersOnDisk: false), [1], "nor a picture file it did not ask for")

        expectEqual(PickDownloads.cancelled(pick, in: [mine, row(pick.pictureFile, byCard: false)], othersOnDisk: false), [0], "a picture file somebody asked for by itself")

        let split = ModelPicks.qwen4
        expect(PickDownloads.anotherSize(of: split, among: [(split.repo + "/UD-Q8_K_XL", "Qwen4-35B-A3B-UD-Q8_K_XL-00001-of-00003.gguf")]))
        expect(PickDownloads.anotherSize(of: split, among: [(split.repo, "Qwen4-35B-A3B-UD-Q8_K_XL.gguf")]))
        expect(!PickDownloads.anotherSize(of: split, among: [(split.repo + "/UD-Q4_K_M", "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"), ("someone/Qwen4-35B-A3B-GGUF", "a.gguf")]))

        expect(PickDownloads.anyBeside([pick], in: [mine, other]), "the other size is listed, though a card has its repository")
        expect(!PickDownloads.anyBeside([pick], in: [mine, pictures]))
        expect(PickDownloads.anyBeside([pick], in: [pictures]), "a picture file by itself can be cancelled from the list")

        expect(PickDownloads.model(of: pick, in: [row(pick.file, .finished, onDisk: false)]) == nil, "finished and since deleted: the card offers it again")
        expectEqual(PickDownloads.model(of: pick, in: [row(pick.file, .finished)]), 0, "finished and about to be found")
        expectEqual(PickDownloads.model(of: pick, in: [row(pick.file, .finished, onDisk: false), mine]), 1)
        for choice in ModelPicks.table.values.flatMap({ $0 }) { expectEqual(HuggingFace.kind(ofPath: choice.pictureFile), .projector, choice.name) }
    }
}

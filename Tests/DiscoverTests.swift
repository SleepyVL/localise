import Foundation

private let GIB: UInt64 = 1024 * 1024 * 1024

private func listing(_ entries: [(String, UInt64)]) -> [HFFile]
{
    entries.map { HFFile(path: $0.0, size: $0.1) }
}

private func eightB() -> [HFModelFile]
{
    HuggingFace.modelFiles(from: listing([
        ("m-Q8_0.gguf", 8_700_000_000), ("m-Q2_K.gguf", 3_200_000_000), ("m-Q4_K_M.gguf", 5_000_000_000),
        ("m-F16.gguf", 16_400_000_000), ("m-Q6_K.gguf", 6_700_000_000), ("m-Q3_K_M.gguf", 4_100_000_000),
        ("mmproj-m-F16.gguf", 900_000_000), ("m.imatrix.gguf", 4_000_000), ("README.md", 2_000)]))
}

private func pick(_ files: [HFModelFile], _ budget: MemoryBudget) -> (id: String, label: String)?
{
    HuggingFace.recommended(in: files) { DiscoverFit.fit(fileBytes: $0.size, budget: budget).verdict }
}

func runDiscoverTests()
{
    print("Discover")

    test("only models are listed, smallest first, and helper files are kept apart")
    {
        let files = listing([
            ("m-Q8_0.gguf", 800), ("m-Q4_K_M.gguf", 500), ("mmproj-m-F16.gguf", 90), ("m.imatrix.gguf", 4),
            ("m-Q4_K_M-lora.gguf", 30), ("BF16/m-BF16-00001-of-00002.gguf", 900), ("BF16/m-BF16-00002-of-00002.gguf", 700),
            ("README.md", 2), ("config.json", 1), ("m-Q4_K_M.gguf.part", 100)])
        let models = HuggingFace.modelFiles(from: files)
        expectEqual(models.map(\.name), ["m-Q4_K_M.gguf", "m-Q8_0.gguf", "m-BF16.gguf"], "models, by size")
        expectEqual(models.map(\.quantisation), ["Q4_K_M", "Q8_0", "BF16"])
        expectEqual(models.last?.size, 1600, "a split model is one row with the size of all its parts")
        expectEqual(models.last?.parts.count, 2)
        expectEqual(models.last?.folder, "BF16")
        let extras = HuggingFace.extraFiles(from: files)
        expectEqual(Set(extras.map(\.name)), ["mmproj-m-F16.gguf", "m.imatrix.gguf", "m-Q4_K_M-lora.gguf"], "the files that are not models")
        expectEqual(extras.first { $0.name.hasPrefix("mmproj") }?.kind, .projector)
        expectEqual(extras.first { $0.name.contains("imatrix") }?.kind, .extra)
        expect(!models.contains { $0.name.hasSuffix(".part") || $0.name == "README.md" }, "nothing that is not a GGUF file")
    }

    test("what a file is for is read from its name and folder")
    {
        expectEqual(HuggingFace.kind(ofPath: "Qwen-35B-Q4_K_M.gguf"), .model)
        expectEqual(HuggingFace.kind(ofPath: "mmproj-Qwen-35B-F16.gguf"), .projector)
        expectEqual(HuggingFace.kind(ofPath: "mmproj/Qwen-35B-F16.gguf"), .projector)
        expectEqual(HuggingFace.kind(ofPath: "Qwen-35B.imatrix.gguf"), .extra)
        expectEqual(HuggingFace.kind(ofPath: "adapters/style-lora-f16.gguf"), .extra)
        //"lora" and "adapter" inside a longer word do not count
        expectEqual(HuggingFace.kind(ofPath: "Explorateur-7B-Q4_K_M.gguf"), .model)
        expectEqual(HuggingFace.kind(ofPath: "Adaptera-7B-Q4_K_M.gguf"), .model)
    }

    test("the file pointed at is the best that fits, and never a 16 bit file when a smaller one fits")
    {
        let files = eightB()
        //F16 needs to fit here too, or the test proves nothing
        let roomy = MemoryBudget.unifiedMemory(ramBytes: 32 * GIB)
        expectEqual(pick(files, roomy)?.id, "m-Q8_0.gguf", "the largest sensible file, not F16")
        expectEqual(pick(files, roomy)?.label, HuggingFace.BEST_THAT_FITS)
        let small = MemoryBudget.unifiedMemory(ramBytes: 8 * GIB)
        expectEqual(pick(files, small)?.id, "m-Q3_K_M.gguf")
        expect(pick(files, MemoryBudget.unifiedMemory(ramBytes: 2 * GIB)) == nil, "no file is pointed at when none can run")
        let only = HuggingFace.modelFiles(from: listing([("m-F16.gguf", 3_000_000_000)]))
        expectEqual(pick(only, roomy)?.id, "m-F16.gguf")
    }

    test("when nothing fits on the graphics card the usual quantisation is pointed at if it runs")
    {
        //Bigger than the 8 GB card, but it still runs partly in normal memory
        let intel = MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GIB)
        let files = HuggingFace.modelFiles(from: listing([
            ("Q4_K_M/big-Q4_K_M-00001-of-00002.gguf", 23_664_328_800), ("Q4_K_M/big-Q4_K_M-00002-of-00002.gguf", 11_520_258_240),
            ("big-Q2_K.gguf", 17_000_000_000), ("big-Q8_0.gguf", 44_000_000_000), ("big-BF16.gguf", 74_000_000_000)]))
        let choice = pick(files, intel)
        expectEqual(choice?.id, "Q4_K_M/big-Q4_K_M.gguf", "the usual quantisation")
        expectEqual(choice?.label, HuggingFace.BEST_THAT_RUNS)
        let fit = DiscoverFit.fit(fileBytes: 35_184_587_040, budget: intel)
        expectEqual(fit.verdict, .partlyOnCPU, "bigger than the card is not too big while it fits in memory")
        expect(fit.canRun)
        expect(fit.detail.contains("graphics card") && fit.detail.contains("processor"), "says where it runs: \(fit.detail)")
        expectEqual(DiscoverFit.fit(fileBytes: 74_000_000_000, budget: intel).verdict, .tooBig, "bigger than memory as a whole is too big")
        let modest = MemoryBudget.discrete(vramMB: 8192, ramBytes: 16 * GIB)
        expectEqual(DiscoverFit.fit(fileBytes: 35_184_587_040, budget: modest).verdict, .tooBig)
        //A listing with a part missing is never picked
        let broken = HuggingFace.modelFiles(from: listing([("big-Q4_K_M-00001-of-00002.gguf", 4_000_000_000)]))
        expect(pick(broken, MemoryBudget.unifiedMemory(ramBytes: 64 * GIB)) == nil, "half a model is not recommended")
    }

    test("the fit says processor on a Mac with no graphics engine, and never mentions a card it has not got")
    {
        let plain = MemoryBudget.processorOnly(ramBytes: 16 * GIB)
        let fit = DiscoverFit.fit(fileBytes: 5_000_000_000, budget: plain)
        expectEqual(fit.verdict, .partlyOnCPU)
        expect(fit.onProcessor, "marked as running on the processor")
        expectEqual(fit.label, "Runs on the processor")
        expect(!fit.detail.contains("graphics card"), "no graphics card in the words: \(fit.detail)")
        expectEqual(DiscoverFit.fit(fileBytes: 40_000_000_000, budget: plain).verdict, .tooBig)
        expect(DiscoverFit.budgetLine(plain).contains("processor"), DiscoverFit.budgetLine(plain))

        let shared = MemoryBudget.unifiedMemory(ramBytes: 24 * GIB)
        let whole = DiscoverFit.fit(fileBytes: 5_000_000_000, budget: shared)
        expectEqual(whole.verdict, .fitsOnGPU)
        expect(!whole.onProcessor)
        expect(whole.detail.contains("shared memory"), whole.detail)
        expect(DiscoverFit.budgetLine(shared).hasPrefix("Fit is checked against"), DiscoverFit.budgetLine(shared))
        expect(DiscoverFit.budgetLine(MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GIB)).contains("graphics card"))
        expect(DiscoverFit.budgetLine(MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GIB)).contains("of this Mac's 64 GB of memory"), "why it is not all 64")
        for budget in [plain, shared, MemoryBudget.discrete(vramMB: 8192, ramBytes: 64 * GIB)]
        {
            for size: UInt64 in [0, 1, 5_000_000_000, 500_000_000_000, UInt64.max / 2]
            {
                let words = DiscoverFit.fit(fileBytes: size, budget: budget)
                expect(!words.detail.contains("GPU") && !words.detail.contains("CPU") && !words.label.contains("GPU"), "plain words only")
            }
        }
    }

    test("a repository's details give its licence, whether it is gated and what it reads")
    {
        let gated = try HuggingFace.decodeInfo(Data(#"{"id":"meta/Llama-9","gated":"manual","private":false,"cardData":{"license":"other","license_name":"llama-9-community"},"pipeline_tag":"image-text-to-text","gguf":{"architecture":"llama","context_length":131072}}"#.utf8))
        expect(gated.gated, "a word in the gated field means gated")
        expectEqual(gated.contextLength, 131072)
        expect(gated.readsImages)
        expect(gated.licence?.lowercased().contains("llama") == true, "a publisher's own licence goes by its name: \(gated.licence ?? "none")")

        let open = try HuggingFace.decodeInfo(Data(#"{"id":"a/b","gated":false,"tags":["gguf","license:apache-2.0"],"gguf":{"context_length":-5}}"#.utf8))
        expect(!open.gated)
        expect(open.licence != nil, "the licence is found among the tags when the card has none")
        expect(open.contextLength == nil, "a context length that makes no sense is dropped")
        expect(!open.readsImages)

        let bare = try HuggingFace.decodeInfo(Data(#"{"id":"a/b"}"#.utf8))
        expect(bare.licence == nil && !bare.gated)
        var threw = false
        do { _ = try HuggingFace.decodeInfo(Data("[1,2]".utf8)) } catch { threw = true }
        expect(threw, "an answer that is not an object is refused, not guessed at")

        let results = try HuggingFace.decodeSearch(Data(#"[{"id":"a/b","downloads":5,"likes":1,"tags":["license:mit"],"gated":"auto"},{"modelId":"c/d"}]"#.utf8))
        expectEqual(results.map(\.id), ["a/b", "c/d"])
        expect(results[0].gated && !results[1].gated)
        expect(results[0].licence != nil && results[1].licence == nil)
    }

    test("each kind of failure has its own plain message")
    {
        expect(HuggingFace.failure(status: 200) == nil)
        expectEqual(HuggingFace.failure(status: 429, wait: 12)?.kind, .limited)
        expect(HuggingFace.failure(status: 429, wait: 12)?.message.contains("12 seconds") == true)
        expect(HuggingFace.failure(status: 429, wait: 600)?.message.contains("10 minutes") == true)
        expect(HuggingFace.failure(status: 429)?.message.contains("in a minute") == true)
        expectEqual(HuggingFace.failure(status: 401)?.kind, .needsAccount)
        expectEqual(HuggingFace.failure(status: 403)?.kind, .needsAccount)
        expectEqual(HuggingFace.failure(status: 404)?.kind, .notFound)
        expectEqual(HuggingFace.failure(status: 503)?.kind, .server)
        expectEqual(HuggingFace.failure(for: URLError(.notConnectedToInternet)).kind, .offline)
        expect(HuggingFace.failure(for: URLError(.notConnectedToInternet)).message.contains("internet"))
        expectEqual(HuggingFace.failure(for: URLError(.timedOut)).kind, .offline)
        for failure in [HuggingFace.failure(status: 429), HuggingFace.failure(status: 500), HuggingFace.failure(status: 401), HuggingFace.failure(for: URLError(.cannotFindHost))]
        {
            expect(failure?.message.isEmpty == false && failure?.message.contains("Error Domain") == false, "words a person can read")
        }
    }
}

func runDiscoverHubTests() async
{
    print("Discover against a stand-in for Hugging Face")

    await asyncTest("search, details and a paged file list come back as the app shows them")
    {
        guard let hub = StubHub("discover-hub") else { expect(false, "the stub server did not start"); return }
        defer { hub.stop() }
        hub.add("pub/alpha-GGUF", "alpha-Q4_K_M.gguf", FakeModel.gguf(values: 3_000, fileType: 15, seed: 1))
        hub.add("pub/alpha-GGUF", "alpha-Q8_0.gguf", FakeModel.gguf(values: 6_000, fileType: 7, seed: 2))
        hub.add("pub/alpha-GGUF", "mmproj-alpha-F16.gguf", FakeModel.gguf(values: 500, fileType: 1, seed: 3))
        hub.add("pub/alpha-GGUF", "BF16/alpha-BF16-00001-of-00002.gguf", FakeModel.gguf(values: 9_000, fileType: 32, seed: 4))
        hub.add("pub/alpha-GGUF", "BF16/alpha-BF16-00002-of-00002.gguf", FakeModel.gguf(values: 8_000, fileType: 32, seed: 5))
        hub.add("pub/alpha-GGUF", "README.md", Data("hello".utf8))
        hub.add("other/beta-GGUF", "beta-Q4_K_M.gguf", FakeModel.gguf(values: 2_000, fileType: 15, seed: 6))

        let found = try await HuggingFace.search("alpha", host: hub.host)
        expectEqual(found.map(\.id), ["pub/alpha-GGUF"], "only what matches")
        expect(found.first?.licence != nil, "the licence comes with the result")
        expectEqual(try await HuggingFace.search("", host: hub.host).count, 2, "an empty search lists what is popular")
        expectEqual(try await HuggingFace.search("nothing-like-this", host: hub.host).count, 0)

        let info = try await HuggingFace.repoInfo(repo: "pub/alpha-GGUF", host: hub.host)
        expect(!info.gated)
        expectEqual(info.contextLength, 4096)
        expect(info.licence != nil)

        //Two entries a page, so the list takes several requests
        hub.setFaults(["page": 2])
        let files = try await HuggingFace.listFiles(repo: "pub/alpha-GGUF", host: hub.host)
        hub.setFaults([:])
        let models = HuggingFace.modelFiles(from: files)
        expectEqual(models.map(\.name), ["alpha-Q4_K_M.gguf", "alpha-Q8_0.gguf", "alpha-BF16.gguf"], "every page was read")
        expectEqual(models.last?.parts.count, 2)
        expect(models.allSatisfy { file in file.parts.allSatisfy { $0.sha256?.count == 64 } }, "each file comes with its published sum")
        expectEqual(HuggingFace.extraFiles(from: files).map(\.name), ["mmproj-alpha-F16.gguf"])
    }

    await asyncTest("rate limiting, a gated repository, a missing one and no network each say what happened")
    {
        guard let hub = StubHub("discover-faults") else { expect(false, "the stub server did not start"); return }
        hub.add("pub/alpha-GGUF", "alpha-Q4_K_M.gguf", FakeModel.gguf(values: 3_000, fileType: 15, seed: 1))

        func failure(_ work: () async throws -> Void) async -> HFFailure?
        {
            do { try await work() } catch { return HuggingFace.failure(for: error) }
            return nil
        }

        hub.setFaults(["api_status": 429, "retry_after": 30])
        let limited = await failure { _ = try await HuggingFace.search("alpha", host: hub.host) }
        expectEqual(limited?.kind, .limited)
        expect(limited?.message.contains("30 seconds") == true, "says when to try again: \(limited?.message ?? "")")
        let limitedFiles = await failure { _ = try await HuggingFace.listFiles(repo: "pub/alpha-GGUF", host: hub.host) }
        expectEqual(limitedFiles?.kind, .limited)

        hub.setFaults(["api_status": 503])
        expectEqual(await failure { _ = try await HuggingFace.search("alpha", host: hub.host) }?.kind, .server)
        hub.setFaults(["api_status": 401])
        expectEqual(await failure { _ = try await HuggingFace.listFiles(repo: "pub/alpha-GGUF", host: hub.host) }?.kind, .needsAccount)

        //A gated repository must say so before any download
        hub.setFaults(["gated": ["pub/alpha-GGUF"]])
        let info = try await HuggingFace.repoInfo(repo: "pub/alpha-GGUF", host: hub.host)
        expect(info.gated, "the details say it is gated")
        let gatedResult = try await HuggingFace.search("alpha", host: hub.host).first
        expect(gatedResult?.gated == true, "and so does the search result")
        hub.setFaults([:])

        expectEqual(await failure { _ = try await HuggingFace.listFiles(repo: "pub/not-here", host: hub.host) }?.kind, .notFound)
        expectEqual(await failure { _ = try await HuggingFace.listFiles(repo: "../etc/passwd", host: hub.host) }?.kind, .notFound,
                    "a name that is not a repository is never sent")
        expect(!((try? String(contentsOf: hub.log, encoding: .utf8)) ?? "").contains("passwd"), "nothing about it reached the server")

        let host = hub.host
        hub.stop()
        let gone = await failure { _ = try await HuggingFace.search("alpha", host: host) }
        expect(gone?.kind == .offline, "a server that cannot be reached reads as no connection: \(String(describing: gone))")
        expect(gone?.message.isEmpty == false)
    }

    await asyncTest("typing sends one search, after the typing stops")
    {
        let debouncer = Debouncer(delay: 0.08)
        let counter = Counter()
        for letter in ["q", "qw", "qwe", "qwen"]
        {
            debouncer.schedule { await counter.add(letter) }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        try await Task.sleep(nanoseconds: 250_000_000)
        expectEqual(await counter.seen, ["qwen"], "only the last of four quick changes was searched for")
        debouncer.schedule { await counter.add("gone") }
        debouncer.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        expectEqual(await counter.seen, ["qwen"], "a search that was called off never runs")
    }
}

private actor Counter
{
    var seen: [String] = []

    func add(_ text: String)
    {
        seen.append(text)
    }
}

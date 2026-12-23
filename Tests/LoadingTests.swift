import Foundation

private func model(_ name: String, publisher: String = "northwind", gigabytes: Double = 1, added: Double? = nil, label: String? = nil,
                   architecture: String = "llama", broken: Bool = false) -> LocalModel
{
    var info = GGUFInfo()
    info.architecture = architecture
    if let label { info.metadata["general.size_label"] = .string(label) }
    if broken { info.missingParts = ["second part"] }
    return LocalModel(url: URL(fileURLWithPath: "/models/\(name).gguf"), publisher: publisher, repository: "\(name)-GGUF", fileName: "\(name).gguf",
                      sizeBytes: UInt64(gigabytes * 1_000_000_000), info: info, added: added.map { Date(timeIntervalSinceReferenceDate: $0) })
}

private func use(_ when: Double, seconds: Double? = nil, way: String? = nil) -> ModelUse
{
    ModelUse(lastLoaded: Date(timeIntervalSinceReferenceDate: when), seconds: seconds, way: way)
}

private func picture() -> PreparedPicture
{
    PreparedPicture(name: "chart.png", data: Data([1, 2, 3]), ending: "png", width: 10, height: 10)
}

func runLoadingTests()
{
    let compass = model("Compass-3B-Q4_K_M", gigabytes: 2, added: 300, label: "3B")
    let atlas = model("Atlas-35B-Q5_K_M", publisher: "harbour-labs", gigabytes: 24, added: 100, label: "35B-A3B", architecture: "qwen4moe")
    let heron = model("Heron-4B-Q8_0", publisher: "fenland", gigabytes: 4, added: 200)
    let all = [compass, atlas, heron]
    func names(_ models: [LocalModel]) -> [String] { models.map { String($0.fileName.prefix { $0 != "-" }) } }

    test("Picking: the filter looks for every word, anywhere")
    {
        expectEqual(names(ModelPicking.filtered(all, by: "")), ["Compass", "Atlas", "Heron"])
        expectEqual(names(ModelPicking.filtered(all, by: "   ")), ["Compass", "Atlas", "Heron"])
        expectEqual(names(ModelPicking.filtered(all, by: "COMPASS")), ["Compass"])
        expectEqual(names(ModelPicking.filtered(all, by: "k_m")), ["Compass", "Atlas"], "the quantisation")
        expectEqual(names(ModelPicking.filtered(all, by: "harbour q5")), ["Atlas"], "the publisher and the quantisation together")
        expectEqual(names(ModelPicking.filtered(all, by: "qwen4")), ["Atlas"], "the kind of model")
        expectEqual(names(ModelPicking.filtered(all, by: "a3b")), ["Atlas"], "the size its publisher gives")
        expectEqual(names(ModelPicking.filtered(all, by: "compass q5")), [], "one word that is nowhere is enough")
    }

    test("Picking: recently used, size and date added")
    {
        let uses = [heron.id: use(50), atlas.id: use(90)]
        expectEqual(names(ModelPicking.ordered(all, by: .recent, uses: uses)), ["Atlas", "Heron", "Compass"], "one never loaded comes last")
        expectEqual(names(ModelPicking.ordered(all, by: .size, uses: uses)), ["Atlas", "Heron", "Compass"])
        expectEqual(names(ModelPicking.ordered(all, by: .added, uses: uses)), ["Compass", "Heron", "Atlas"])
        expectEqual(names(ModelPicking.ordered(all, by: .recent, uses: [:])), ["Atlas", "Compass", "Heron"], "nothing known: by name")
        expectEqual(names(ModelPicking.ordered(all, by: .recent, uses: [:], lastID: heron.id)), ["Heron", "Atlas", "Compass"], "settings from before dates were kept")
        expectEqual(names(ModelPicking.ordered(all, by: .recent, uses: [atlas.id: use(-9_000)], lastID: heron.id)), ["Atlas", "Heron", "Compass"], "a date always beats none")
        let numbered = [model("Part-10B"), model("Part-9B")]
        expectEqual(ModelPicking.ordered(numbered, by: .recent, uses: [:]).map(\.displayName), ["Part-9B", "Part-10B"], "9 comes before 10")
    }

    test("Picking: the model used last")
    {
        func starting(_ models: [LocalModel], _ uses: [String: ModelUse], _ last: String? = nil) -> String?
        {
            ModelPicking.starting(models, uses: uses, lastID: last).map { names([$0])[0] }
        }
        expectEqual(starting(all, [heron.id: use(50), atlas.id: use(90)]), "Atlas")
        expectEqual(starting([compass, heron], [heron.id: use(50), atlas.id: use(90)], atlas.id), "Heron", "the last one was deleted, so the one before it")
        expectEqual(starting(all, [:], compass.id), "Compass", "settings from before dates were kept")
        expectEqual(starting(all, [:]), nil, "several, and none was ever used: nobody can say which")
        expectEqual(starting([heron], [:]), "Heron", "the only one there is")
        expectEqual(starting([], [:]), nil)
        let broken = model("Pilot-12B", broken: true)
        expectEqual(starting([broken, compass, heron], [broken.id: use(99), heron.id: use(5)]), "Heron", "one that is not whole is passed over")
        expect(!broken.canBeLoaded && compass.canBeLoaded)
    }

    test("Picking: Option turns the switch round")
    {
        expect(!ModelPicking.opensSettings(settingsFirst: false, option: false))
        expect(ModelPicking.opensSettings(settingsFirst: false, option: true))
        expect(ModelPicking.opensSettings(settingsFirst: true, option: false))
        expect(!ModelPicking.opensSettings(settingsFirst: true, option: true))
    }

    test("Loading: the time it should take comes only from a load done the same way")
    {
        expectEqual(ModelPicking.expectedSeconds(use(1, seconds: 41.4, way: "metal tiered"), way: "metal tiered"), 41)
        expectEqual(ModelPicking.expectedSeconds(use(1, seconds: 41.4, way: "metal tiered"), way: "vulkan"), nil)
        expectEqual(ModelPicking.expectedSeconds(use(1, seconds: 0.8, way: "vulkan"), way: "vulkan"), nil, "too quick to say")
        expectEqual(ModelPicking.expectedSeconds(use(1), way: "vulkan"), nil)
        expectEqual(ModelPicking.expectedSeconds(nil, way: "vulkan"), nil)
        expectEqual(ModelPicking.loadingWords(step: "Opening", progress: 0, seconds: 3, expected: nil), "Opening · 3 s")
        expectEqual(ModelPicking.loadingWords(step: "Opening", progress: 0, seconds: 3, expected: 12), "Opening · 3 of about 12 s", "no percentage is made up")
        expectEqual(ModelPicking.loadingWords(step: "Opening", progress: 0, seconds: 13, expected: 12), "Opening · 13 s", "past it, the guess is dropped")
        expectEqual(ModelPicking.loadingWords(step: "Reading weights", progress: 0.42, seconds: 8, expected: 12), "Reading weights 42% · 8 of about 12 s")
    }

    test("Context: what can be typed")
    {
        expectEqual(ContextChoice.parse("32768"), 32768)
        expectEqual(ContextChoice.parse(" 32,768 "), 32768)
        expectEqual(ContextChoice.parse("32k"), 32768)
        expectEqual(ContextChoice.parse("128 K"), 131072)
        for wrong in ["", "k", "-5", "3.5", "many", "99999999999999999999"] { expectEqual(ContextChoice.parse(wrong), nil, wrong) }
        expectEqual(ContextChoice.clamped(100, limit: 32768), 2048)
        expectEqual(ContextChoice.clamped(500_000, limit: 32768), 32768)
        expectEqual(ContextChoice.clamped(5000, limit: 32768), 5000)
        expectEqual(ContextChoice.clamped(5000, limit: 1024), 1024, "a model with a short context gets all of it")
    }

    test("Context: the lengths offered, with 100k among them")
    {
        expectEqual(ContextChoice.steps(upTo: 262_144), [2048, 4096, 8192, 16384, 32768, 65536, 102_400, 131_072, 262_144])
        expectEqual(ContextChoice.steps(upTo: 40960), FitCalculator.contextSteps(upTo: 40960))
        expectEqual(ContextChoice.steps(upTo: 102_400).filter { $0 == 102_400 }.count, 1)
        expectEqual(ContextChoice.parse("100k"), 102_400)
        expectEqual(ContextChoice.position(of: 102_400, in: ContextChoice.steps(upTo: 262_144)), 6)
    }

    test("Reading a long chat: how far it is, and only when that is worth saying")
    {
        func progress(_ json: String) -> ReadingProgress? { ReadingProgress.decode(JSONValue.parse(json)) }
        let half = progress(#"{"total":90000,"cache":10000,"processed":50000,"time_ms":1000000}"#)
        expectEqual(half?.fraction, 0.5)
        expectEqual(half?.secondsLeft(), 1000)
        expectEqual(half?.words(), "Reading the chat, 50% · about 17 min left")
        expectEqual(half?.words(after: 950), "Reading the chat, 50% · under a minute left")
        expectEqual(half?.words(after: 5000), "Reading the chat, 50% · under a minute left", "never less than nothing")
        //Real timings: 47 s for the first 2,048 tokens and 715 s for 18,432
        func real(_ read: Int, _ seconds: Double, of total: Int = 18432) -> ReadingProgress { ReadingProgress(total: total, cached: 0, processed: read, milliseconds: seconds * 1000) }
        let guess = (real(10240, 319.97).secondsLeft(since: real(2048, 47.22)) ?? 0) + 319.97
        expect(abs(guess - 715.32) < 30, "\(guess) s against 715")
        expectEqual(real(18432, 715.32, of: 102_400).words(since: real(2048, 47.22)), "Reading the chat, 18% · about 3.2 hours left")
        expectEqual(half?.secondsLeft(since: half), 1000, "one report twice shows nothing new")
        let start = progress(#"{"total":90000,"cache":0,"processed":0,"time_ms":0}"#)
        expectEqual(start?.words(), "Reading the chat, 0%", "no guess before there is a speed")
        expect(start?.worthSaying == true && half?.worthSaying == true)
        expect(progress(#"{"total":90000,"cache":89000,"processed":89000,"time_ms":0}"#)?.worthSaying == false, "nearly all of it was known")
        expect(progress(#"{"total":9000,"cache":0,"processed":9000,"time_ms":9}"#)?.worthSaying == false, "finished")
        for wrong in ["{}", "7", #"{"total":0}"#, #"{"total":-4}"#] { expect(progress(wrong) == nil, wrong) }
        expectEqual(progress(#"{"total":100,"cache":500,"processed":-3}"#), ReadingProgress(total: 100, cached: 100, processed: 100, milliseconds: 0))
    }

    test("Context: the slider's place for a length")
    {
        let steps = FitCalculator.contextSteps(upTo: 40960)
        expectEqual(steps, [2048, 4096, 8192, 16384, 32768, 40960])
        for (index, step) in steps.enumerated() { expectEqual(ContextChoice.position(of: step, in: steps), Double(index)) }
        let between = ContextChoice.position(of: 12000, in: steps)
        expect(between > 2 && between < 3, "\(between)")
        expectEqual(ContextChoice.position(of: 99999, in: steps), 5)
        expectEqual(ContextChoice.position(of: 10, in: steps), 0)
        expectEqual(ContextChoice.position(of: 10, in: []), 0)
    }

    test("Settings: what is remembered about models survives a save, and a bad value costs nothing else")
    {
        let file = temporaryFolder("uses").appendingPathComponent("settings.json")
        var settings = AppSettings()
        settings.modelUse["a/b/c.gguf"] = use(1234.5, seconds: 12.25, way: "metal")
        settings.modelOrder = .size
        settings.settingsBeforeOpening = false
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file), settings)
        try Data(#"{"systemPrompt": "Be brief", "modelOrder": "colour", "modelUse": 7, "settingsFirst": false, "settingsBeforeOpening": "yes"}"#.utf8).write(to: file)
        let read = AppSettings.load(from: file)
        expectEqual(read.systemPrompt, "Be brief")
        expectEqual(read.modelOrder, .recent)
        expect(read.modelUse.isEmpty && read.settingsBeforeOpening)
    }

    test("Settings: back to Automatic leaves the sampling alone")
    {
        let chosen = ModelSettings(contextLength: 4096, gpuLayers: 3, layering: "tiered", pictures: false, temperature: 0.3, systemPrompt: "Be brief")
        expect(chosen.hasLoadChoices)
        expectEqual(chosen.withoutLoadChoices, ModelSettings(temperature: 0.3, systemPrompt: "Be brief"))
        expect(!chosen.withoutLoadChoices.hasLoadChoices && !ModelSettings().hasLoadChoices)
    }

    test("Library: a model knows when it was added")
    {
        let folder = temporaryFolder("added")
        let before = Date().addingTimeInterval(-5)
        try FakeModel.write(FakeModel.gguf(), to: folder.appendingPathComponent("a/b/Model-Q4_K_M.gguf"))
        let added = ModelLibrary(folder: folder).scan().first?.added
        expect(added.map { $0 > before && $0 < Date().addingTimeInterval(5) } == true, "\(String(describing: added))")
    }

    runWaitingTests()
}

private func runWaitingTests()
{
    let chat = UUID()
    let words = WaitingMessage(text: "Hello", chat: chat)
    let shown = WaitingMessage(text: "What is this?", pictures: [picture()], chat: chat)
    func holding(_ message: WaitingMessage) -> WaitingSend
    {
        var waiting = WaitingSend()
        expect(waiting.hold(message))
        return waiting
    }

    test("Waiting: sent once when the model has loaded, and never twice")
    {
        var waiting = holding(words)
        expect(!waiting.hold(words), "Return pressed again")
        expectEqual(waiting.take(.loaded(seesPictures: false)), .send(words))
        expectEqual(waiting.take(.loaded(seesPictures: false)), .nothing)
        expect(!waiting.isWaiting)
    }

    test("Waiting: a load that fails or is cancelled leaves it in the box")
    {
        for event in [WaitingSend.Event.failed, .stopped]
        {
            var waiting = holding(words)
            expectEqual(waiting.take(event), .leave)
            expectEqual(waiting.take(.loaded(seesPictures: true)), .nothing, "a later load does not send it by surprise")
        }
    }

    test("Waiting: a load that does not fit waits for the answer")
    {
        var waiting = holding(words)
        expectEqual(waiting.take(.asking), .nothing)
        expect(waiting.isWaiting)
        var turnedDown = waiting
        expectEqual(waiting.take(.loaded(seesPictures: false)), .send(words), "Load anyway")
        expectEqual(turnedDown.take(.stopped), .leave, "Cancel")
    }

    test("Waiting: changing the box takes it back")
    {
        var waiting = holding(words)
        expectEqual(waiting.take(.edited), .leave)
        expectEqual(waiting.take(.loaded(seesPictures: false)), .nothing)
        expect(waiting.hold(words), "and Send works again")
    }

    test("Waiting: it goes to the chat it was written in")
    {
        var waiting = holding(words)
        expectEqual(waiting.take(.deleted(UUID())), .nothing, "another chat was deleted")
        if case .send(let message) = waiting.take(.loaded(seesPictures: false)) { expectEqual(message.chat, chat) } else { expect(false, "it was sent") }
        var orphan = holding(words)
        expectEqual(orphan.take(.deleted(chat)), .leave, "its own chat was deleted")
        expectEqual(orphan.take(.loaded(seesPictures: false)), .nothing)
    }

    test("Waiting: pictures only go to a model that can see them")
    {
        var waiting = holding(shown)
        expectEqual(waiting.take(.loaded(seesPictures: true)), .send(shown))
        var blind = holding(shown)
        expectEqual(blind.take(.loaded(seesPictures: false)), .leaveForPictures)
        expectEqual(blind.take(.loaded(seesPictures: true)), .nothing)
    }

    test("Waiting: with nothing waiting, nothing happens")
    {
        var waiting = WaitingSend()
        for event in [WaitingSend.Event.loaded(seesPictures: true), .asking, .failed, .stopped, .edited, .deleted(chat)] { expectEqual(waiting.take(event), .nothing) }
    }
}

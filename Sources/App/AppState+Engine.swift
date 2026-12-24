import Foundation

struct MemoryUse: Equatable
{
    var bytes: UInt64
    var limit: UInt64
    var onCard: Bool
    var estimated: Bool //No reading yet, so the plan's figure

    var fraction: Double { limit > 0 ? Double(bytes) / Double(limit) : 0 }
}

struct LoadedModel: Equatable
{
    var modelID: String
    var displayName: String
    var contextLength: Int //What the engine says it is really using
    var estimate: LoadEstimate
    var host: String
    var port: Int
    var loadSeconds: Double
    var supportsTools: Bool
    var engineID = ""
    var options: EngineArguments.Options? //What the engine was started with, to tell when a reload is due
    var serverOffered = false
    var seesPictures = false //The engine's own word, not the file's
    var picturesProblem: String?
    var past: [PastRun] = [] //What the plan was made with, so what is learned since does not ask for a reload
    var tried: [PastRun] = []
    var pressed = Date() //When Open was pressed

    var pictureSizes: PictureSizes { estimate.pictures?.sizes ?? PictureSizes() }
}

//A load that failed in a way that another plan may get round
struct FailedLoad
{
    static let MOST = 4 //Loading takes a while, so do not go on for ever

    var kind: PastRun.Failure
    var message: String
    var log: String
    var tried: [PastRun] //Since Open was pressed
    var crowded = false //Other programs had the memory, so this says nothing about the model
    var pressed = Date()
}

enum LoadState: Equatable
{
    case unloaded
    case needsConfirmation(modelID: String, estimate: LoadEstimate, short: MemoryShortage? = nil) //short: it fits, but other apps have the memory
    case loading(modelID: String, progress: Double)
    case loaded(LoadedModel)
    case failed(String)
}

enum DraftingState: Equatable
{
    case notOffered //No measured gain for this kind of model, or the file has no draft block
    case engineLacksIt //This build of the engine does not list the option
    case on
    case off
    case refused //The engine cannot use this file's draft layers
    case notStarted //The engine opened the model but went on without it
}

struct LoadFailure: Equatable
{
    var message: String
    var log = ""
    var modelName = ""
    var modelID = ""
    var offersAutomatic = false
}

@MainActor
extension AppState
{
    func refreshEngines()
    {
        engines = EngineCatalogue.discover(in: EngineCatalogue.searchFolders())
        engine = EngineCatalogue.choose(from: engines, preferredID: settings.engineID)
        engineCapabilities = .unknown
        otherEngineHelp = [:]
        if let problem = AppSettings.loadProblem, settingsProblem == nil
        {
            settingsProblem = problem
            appendLog("Localise: " + problem)
        }
        if let engine
        {
            Task.detached
            {
                let capabilities = EngineProcess.probe(engine)
                await self.apply(capabilities, for: engine)
            }
            for other in enginePool.companions(of: engine) { Task { await askForOptions(other) } }
        }
    }

    var enginePool: EnginePool { EnginePool(engines: engines, help: otherEngineHelp) }

    private func askForOptions(_ other: Engine) async
    {
        let help = await Task.detached { EngineProcess.probe(other) }.value
        guard engines.contains(other), otherEngineHelp[other.id] == nil else { return } //Rescanned, or already asked
        otherEngineHelp[other.id] = help
        if let failure = help.failure { appendLog("Localise: \(other.id): " + failure) }
    }

    //A layering can bring its own engine
    var engineInUse: Engine? { process?.engine ?? engine }
    var capabilitiesInUse: EngineCapabilities { process?.capabilities ?? engineCapabilities }

    var budgetInUse: MemoryBudget { loadedModel?.estimate.budget(main: budget) ?? budget }

    func plannedEngine(for model: LocalModel) -> Engine?
    {
        estimate(for: model)?.companion?.engine ?? engine
    }

    private func apply(_ capabilities: EngineCapabilities, for probed: Engine)
    {
        guard engine == probed else { return } //Another engine was chosen meanwhile
        engineCapabilities = capabilities
        if let failure = capabilities.failure { appendLog("Localise: " + failure) }
    }

    var loadedModel: LoadedModel?
    {
        if case .loaded(let model) = loadState { return model }
        return nil
    }

    var budget: MemoryBudget
    {
        engine?.budget(ramBytes: ramBytes, capabilities: engineCapabilities, pool: enginePool) ?? MemoryBudget.processorOnly(ramBytes: ramBytes)
    }

    func loadChoices(for id: String, info: GGUFInfo? = nil) -> LoadChoices
    {
        let saved = modelSettings(id)
        var choices = LoadChoices(contextLength: saved.contextLength, gpuLayers: saved.gpuLayers, cpuExpertLayers: saved.cpuExpertLayers)
        choices.flashAttention = engine?.flashAttention(choice: saved.flashAttention) ?? true
        choices.layering = saved.layering
        choices.flashChoice = saved.flashAttention
        choices.draftingWanted = saved.drafting != false
        if saved.pictures != false, picturesRefused[id] == nil, engineCapabilities == .unknown || engineCapabilities.supports("--mmproj")
        {
            choices.pictures = models.first { $0.id == id }?.pictureReader
        }
        if let info = info ?? models.first(where: { $0.id == id })?.info { choices.drafting = drafting(info: info, id: id) == .on }
        //Without the option the engine cannot keep experts in memory
        if !engineCapabilities.supportsExpertPlacement { choices.cpuExpertLayers = 0 }
        return choices
    }

    func estimate(for model: LocalModel) -> LoadEstimate?
    {
        guard let info = model.info else { return nil }
        return plan(info: remembering(info, id: model.id), id: model.id)
    }

    private func runKey(_ info: GGUFInfo, id: String) -> String
    {
        PastRuns.key(id: id, bytes: info.weightBytes, mac: MemorySpeed.model, ramBytes: ramBytes, engine: "\(engine?.id ?? "") \(engine?.manifest.llamaCppVersion ?? "")")
    }

    //Adds what happened the last times this file was opened here
    func remembering(_ info: GGUFInfo, id: String) -> GGUFInfo
    {
        var result = info
        if let loaded = loadedModel, loaded.modelID == id { (result.past, result.tried) = (loaded.past, loaded.tried) }
        else { result.past = pastRuns.runs(runKey(info, id: id)) }
        return result
    }

    //For the self-tests, so that no question comes up about memory that other apps hold
    func ignoreOtherApps()
    {
        freeMemory = { FreeMemory.Reading(free: ProcessInfo.processInfo.physicalMemory, wired: 0) }
    }

    //Said before opening
    func crowdedNote(for model: LocalModel, estimate: LoadEstimate) -> String?
    {
        guard loadedModel?.modelID != model.id else { return nil }
        return estimate.crowdedNote(free: freeOnceClosed(), budget: estimate.budget(main: budget))
    }

    //The model in use now is closed first, so what it gives back counts
    private func freeOnceClosed() -> UInt64?
    {
        guard let now = freeMemory() else { return nil }
        guard let process, process.isRunning else { return now.free }
        let held = (loadedModel ?? askedOver)?.estimate
        let onChip = held.map { $0.unified && !$0.strategy.nothingOnCard } ?? budget.unified
        return now.free + FreeMemory.givenBack(plan: held?.ramBytes ?? .max, footprint: process.memory().footprintBytes, wired: onChip ? now.wired : 0)
    }

    private func shortage(_ estimate: LoadEstimate) async -> MemoryShortage?
    {
        //An engine that was only just closed may still hold its memory
        let deadline = Date().addingTimeInterval(3)
        while closingProcess?.isRunning == true, estimate.shortage(free: freeOnceClosed()) != nil, Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        var short = estimate.shortage(free: freeOnceClosed())
        short?.closing = loadedModel.map { name(of: $0) }
        return short
    }

    func forgetFailures(_ id: String)
    {
        pastRuns.forgetFailures(id: id)
        guard var loaded = loadedModel, loaded.modelID == id else { return }
        loaded.past.removeAll { $0.failure != nil }
        loaded.tried = []
        if loaded != loadedModel { loadState = .loaded(loaded) }
    }

    func learnSpeed(_ message: ChatMessage)
    {
        guard let loaded = loadedModel, let info = models.first(where: { $0.id == loaded.modelID })?.info else { return }
        pastRuns.replied(loaded.estimate, message,
                         expected: RunOutlook.tokensPerSecond(loaded.estimate, info: info, speed: memorySpeed), opening: loaded.pressed, key: runKey(info, id: loaded.modelID))
    }

    //What to go on from after a failure, nil when it says nothing about the plan. A way chosen by hand is not second-guessed
    //own: memory that the failed engine still holds
    private func next(_ failure: PastRun.Failure?, estimate: LoadEstimate, info: GGUFInfo, id: String, message: String, log: String,
                      own: UInt64 = 0, crowded: Bool = false, replying: Bool = false, pressed: Date) -> (failed: FailedLoad, goesOn: Bool)?
    {
        guard let failure, modelSettings(id).layering == nil, estimate.verdict != .tooBig else { return nil }
        var run = PastRun(estimate, failure: failure, date: pressed)
        run.replying = replying
        var failed = FailedLoad(kind: failure, message: message, log: log, tried: info.tried + [run], crowded: crowded, pressed: pressed)
        if failure == .memory, !run.needsTwo, let free = FreeMemory.bytes(), free + own < run.asked { failed.crowded = true }
        var known = info
        known.tried = failed.tried
        return (failed, failed.tried.count <= FailedLoad.MOST && plan(info: known, id: id).verdict != .tooBig)
    }

    private func remember(_ failed: FailedLoad?, key: String)
    {
        guard let failed, !failed.crowded else { return }
        for run in failed.tried { pastRuns.failed(run, key: key) }
    }

    func plan(info: GGUFInfo, id: String) -> LoadEstimate
    {
        FitCalculator.plan(info: info, budget: budget, preferredContext: settings.preferredContext, choices: loadChoices(for: id, info: info))
    }

    func drafting(info: GGUFInfo, id: String) -> DraftingState
    {
        guard let engine, let draft = engine.draft(for: info), let type = draft.type else { return .notOffered }
        //Not asked yet is not a no
        if engineCapabilities != .unknown, !engineCapabilities.supportsDraft(type) { return .engineLacksIt }
        return modelSettings(id).drafting == false ? .off : .on
    }

    func drafting(for model: LocalModel) -> DraftingState
    {
        guard let info = model.info else { return .notOffered }
        if engineReport.draftingRefused || engineReport.draftingMissing, let loaded = loadedModel, loaded.modelID == model.id, loaded.options?.draftType != nil, modelSettings(model.id).drafting != false { return engineReport.draftingRefused ? .refused : .notStarted }
        if let other = plan(info: remembering(info, id: model.id), id: model.id).companion
        {
            if other.engine.draft(for: info) == nil { return .notOffered }
            if !other.drafts(info, wanted: true) { return .engineLacksIt }
            return modelSettings(model.id).drafting == false ? .off : .on
        }
        return drafting(info: info, id: model.id)
    }

    func layouts(for model: LocalModel) -> [LayoutTuning]
    {
        model.info.map { FitCalculator.layouts(for: $0, budget: budget) } ?? []
    }

    //nil when the engine's own arguments decide
    func plannedThreads(for model: LocalModel) -> Int?
    {
        plannedEngine(for: model).flatMap { threads(engine: $0, model: model, estimate: estimate(for: model)) }
    }

    private func threads(engine: Engine, model: LocalModel, estimate: LoadEstimate?) -> Int?
    {
        EngineTuning.threads(user: settings.threads, engine: engine, capped: engine.capsThreads(for: model.info),
                             fast: estimate?.strategy == .fromDisk ? EngineTuning.diskThreads() : EngineTuning.fastCores())
    }

    var thinkingOffRequestBody: [String: JSONValue]?
    {
        engineInUse?.manifest.reasoning?.value?.offRequestBody?.objectValue
    }

    var thinkingBudgetRequestKey: String?
    {
        engineInUse?.manifest.reasoning?.value?.budgetRequestKey
    }

    func automaticPlan(for model: LocalModel) -> LoadEstimate?
    {
        guard let info = model.info else { return nil }
        var choices = LoadChoices.automatic
        choices.flashAttention = engine?.flashAttention(choice: modelSettings(model.id).flashAttention) ?? true
        choices.layering = modelSettings(model.id).layering //Auto layers depend on the layering
        choices.flashChoice = modelSettings(model.id).flashAttention
        choices.draftingWanted = modelSettings(model.id).drafting != false
        choices.drafting = drafting(info: info, id: model.id) == .on
        choices.pictures = loadChoices(for: model.id, info: info).pictures
        if !engineCapabilities.supportsExpertPlacement { choices.cpuExpertLayers = 0 }
        return FitCalculator.plan(info: remembering(info, id: model.id), budget: budget, preferredContext: settings.preferredContext, choices: choices)
    }

    //This Mac only, unless the user offered it to the network
    private var wantedHost: String
    {
        settings.serverExposed && settings.serverOnNetwork ? "0.0.0.0" : "127.0.0.1"
    }

    //Only asked for when the server is offered
    private var wantedAPIKey: String?
    {
        let key = settings.serverAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return settings.serverExposed && !key.isEmpty ? key : nil
    }

    var engineAPIKey: String? { loadedModel?.options?.apiKey }

    func launchOptions(model: LocalModel, estimate: LoadEstimate, engine main: Engine, port: Int, blockCount: Int) -> EngineArguments.Options
    {
        let other = estimate.companion
        let engine = other?.engine ?? main
        var options = EngineArguments.Options(modelPath: model.url.path, port: port,
                                              contextLength: estimate.contextLength, gpuLayers: estimate.gpuLayers)
        options.host = wantedHost
        options.flashAttention = EngineArguments.flashAttentionArgument(engine: engine, choice: modelSettings(model.id).flashAttention)
        options.apiKey = wantedAPIKey
        options.modelName = settings.serverExposed ? model.displayName : nil
        //The user's figure, then the engine's, then this Mac's fast cores
        options.threads = threads(engine: engine, model: model, estimate: estimate)
        if estimate.strategy == .fromDisk, settings.threads == nil { options.readingThreads = EngineTuning.diskReaders() }
        options.cpuExpertLayers = estimate.cpuExpertLayers
        options.blockCount = blockCount
        options.pictures = estimate.pictures
        EngineArguments.follow(estimate, options: &options)
        if let info = model.info,
           other?.drafts(info, wanted: modelSettings(model.id).drafting != false) ?? (drafting(info: info, id: model.id) == .on),
           let draft = engine.draft(for: info)
        {
            options.draftType = draft.type
            options.draftArgs = draft.args ?? []
        }
        else if let info = model.info, modelSettings(model.id).drafting != false { EngineArguments.draftFromDisk(info, options: &options) }
        return options
    }

    var needsReload: Bool
    {
        guard let loaded = loadedModel, let started = loaded.options, let engine,
              let model = models.first(where: { $0.id == loaded.modelID }), let now = estimate(for: model) else { return false }
        if (now.companion?.engine ?? engine).id != loaded.engineID { return true }
        if settings.serverExposed != loaded.serverOffered { return true }
        //A private port changes every time, so it does not count
        let port = settings.serverExposed ? settings.serverPort : started.port
        let wanted = launchOptions(model: model, estimate: now, engine: engine, port: port, blockCount: started.blockCount)
        return wanted != started
    }

    private func fail(_ message: String, log: String = "", model: LocalModel, layering: LayoutTuning? = nil, offersAutomatic: Bool? = nil)
    {
        let message = EngineFailure.describe(message, layering: layering)
        memoryTimer?.invalidate()
        memoryTimer = nil
        engineMemoryBytes = 0
        engineMemory = EngineProcess.Memory()
        loadStarted = nil
        lastFailure = LoadFailure(message: message, log: log, modelName: model.displayName, modelID: model.id,
                                  offersAutomatic: offersAutomatic ?? EngineFailure.offersAutomatic(layering: layering, chosen: modelSettings(model.id).layering))
        loadState = .failed(message)
        appendLog("Localise: " + message.replacingOccurrences(of: "\n", with: " "))
        settleWaiting(.failed)
    }

    //Only ever runs on a click, so it cannot loop
    func returnToAutomaticLayering()
    {
        guard let failure = lastFailure, failure.offersAutomatic, let model = models.first(where: { $0.id == failure.modelID }) else { return }
        updateModelSettings(model.id) { $0.chooseLayering(nil) }
        begin(model)
    }

    //Restarts an engine that can no longer calculate, but only once
    func recoverIfNeeded(from replied: EngineProcess, conversationID: UUID)
    {
        guard let reply = lastReply else { return }
        lastReply = nil
        guard process === replied, let loaded = loadedModel else { return } //Closed or replaced meanwhile
        let step = recovery.step(after: reply.message, engineFailed: reply.engineFailed)
        if step == .nothing { return }
        let log = replied.tail(60)
        guard let model = models.first(where: { $0.id == loaded.modelID }) else
        {
            unload()
            loadState = .failed("The engine stopped working, and \(loaded.displayName) is no longer in the models folder.")
            return
        }
        var info = model.info
        info?.past = loaded.past
        info?.tried = loaded.tried
        let failure = EngineFailure.kind(log: log)
        let next = info.flatMap
        {
            self.next(failure, estimate: loaded.estimate, info: $0, id: model.id, message: EngineRecovery.CUT_SHORT, log: log, own: replied.memory().inUseBytes, replying: true, pressed: loaded.pressed)
        }
        if step == .reload
        {
            //Out of memory once is out of memory again, so then it is planned anew
            let lighter = failure == .memory && next?.goesOn == true
            Task
            {
                await load(model, again: lighter ? nil : loaded, after: lighter ? next?.failed : nil)
                if recovery.onTrial, loadedModel?.modelID == loaded.modelID { setError(EngineRecovery.LOADED_AGAIN, on: reply.message.id, in: conversationID) }
            }
            return
        }
        if let info { remember(next?.failed, key: runKey(info, id: model.id)) }
        unload()
        let layering = loaded.estimate.layering
        let usual = model.info.flatMap { FitCalculator.defaultLayout(for: $0, budget: budget) }?.id
        fail(EngineRecovery.GAVE_UP, log: log, model: model, layering: layering,
             offersAutomatic: EngineRecovery.offersAutomatic(layering: layering, chosen: modelSettings(model.id).layering, usual: usual))
    }

    private func describe(_ error: Error, file: URL) -> String
    {
        let name = file.lastPathComponent
        switch error as? GGUFError
        {
        case .notGGUF: return "\(name) is not a GGUF model file. It may be a web page saved in place of the download, or a different kind of file renamed."
        case .truncated: return "\(name) is cut short or damaged: its header ends before it should. The download or copy did not finish, so fetch it again."
        case .unsupportedVersion(let version): return "\(name) is a GGUF file of a version this app does not read (version \(version))."
        case .badValueType: return "\(name) is damaged: its header holds a value this app cannot read."
        case nil: return "\(name) could not be opened: \(error.localizedDescription)"
        }
    }

    //Asks first if the load will not fit, unless forced, or if other apps have the memory
    //thoughShort: the answer to that second question, which is no reason to forget what failed before
    //again: restart after a failure, exactly as it was. blind: why the picture file failed, so load without it
    //after: a failure that has been noted, so the plan is another one now
    func load(_ model: LocalModel, force: Bool = false, thoughShort: Bool = false, again: LoadedModel? = nil, blind: String? = nil, after: FailedLoad? = nil) async
    {
        lastFailure = nil
        planNotice = nil
        if again == nil && after == nil || blind != nil { picturesRefused[model.id] = blind }
        if force, again == nil, blind == nil { forgetFailures(model.id) }
        if again == nil, after == nil
        {
            recovery = EngineRecovery()
            if selectedModelID != model.id { selectedModelID = model.id }
        }
        let force = force || again != nil || blind != nil
        loadNumber += 1
        let asked = loadNumber
        if loadedModel == nil
        {
            engineReport = EngineLogReport()
            expectedSeconds = nil
            loadStarted = Date()
            loadState = .loading(modelID: model.id, progress: 0)
        }
        guard let main = (again.flatMap { before in engines.first { $0.id == before.engineID } }) ?? engine else
        {
            clearEngine()
            fail(EngineCatalogue.whyNone(among: engines), model: model)
            return
        }

        //What fits depends on what the engine can do, and straight after opening the app it may not have answered yet
        if engineCapabilities == .unknown, main == engine
        {
            let capabilities = await Task.detached { EngineProcess.probe(main) }.value
            guard asked == loadNumber else { return }
            apply(capabilities, for: main)
        }

        //Read again in case the file changed. In the background, the disk may be slow
        let url = model.url
        let read = await Task.detached(priority: .userInitiated)
        { () -> Result<GGUFInfo, Error>? in
            FileManager.default.fileExists(atPath: url.path) ? Result { try GGUF.read(url: url) } : nil
        }.value
        guard asked == loadNumber else { return } //Another load or a cancel came in meanwhile
        var info: GGUFInfo
        switch read
        {
        case .success(let found)?: info = found
        case .failure(let error)?:
            clearEngine()
            fail(describe(error, file: url), model: model)
            return
        case nil:
            clearEngine()
            fail("\(model.fileName) is no longer in the models folder.", model: model)
            return
        }
        if let blocker = info.loadBlocker
        {
            clearEngine()
            fail(blocker, model: model)
            return
        }

        let again = blind == nil ? again : nil
        let key = runKey(info, id: model.id)
        info.past = again?.past ?? pastRuns.runs(key)
        info.tried = again?.tried ?? after?.tried ?? []
        let pressed = again?.pressed ?? after?.pressed ?? Date()
        var estimate = again?.estimate ?? plan(info: info, id: model.id)
        if estimate.verdict == .tooBig && !force
        {
            if let after
            {
                remember(after, key: key)
                fail(after.message, log: after.log, model: model)
            }
            else { ask(about: model, estimate: estimate) }
            return
        }
        let asksWhenShort = !force && !thoughShort && after == nil
        let first = estimate
        if asksWhenShort
        {
            let short = await shortage(estimate)
            guard asked == loadNumber else { return }
            if let short { return ask(about: model, estimate: estimate, short: short) }
        }

        //The old engine must be gone before the new one asks for the same memory
        let old = process
        clearEngine()
        let number = loadNumber //clearEngine moved it on
        loadState = .loading(modelID: model.id, progress: 0)
        engineLog = again == nil && blind == nil && after == nil ? [] : Array(engineLog.suffix(60)) //Keep what the engine said as it failed
        if let blind { appendLog("Localise: the engine did not start with the model's picture file, so the model is loaded without it. " + blind) }
        else if let after { appendLog("Localise: " + after.kind.notice(name: model.displayName, opened: estimate)) }
        else if again != nil { appendLog("Localise: the engine stopped working (compute error), so it was stopped and the model is loaded again.") }
        engineReport = EngineLogReport()
        let started = Date()
        expectedSeconds = expected(model, estimate)
        loadStarted = started
        await old?.waitForExit()
        guard number == loadNumber else { return }
        if again == nil, after == nil, !thoughShort { planNotice = estimate.crowdedNote(free: freeMemory()?.free, budget: estimate.budget(main: budget)) }

        //A layering's own engine has to be asked first, and its answer can change the plan
        while again == nil, let other = estimate.companion?.engine, otherEngineHelp[other.id] == nil
        {
            await askForOptions(other)
            guard number == loadNumber else { return }
            if !engines.contains(other) { break }
            estimate = plan(info: info, id: model.id)
        }
        if estimate.verdict == .tooBig && !force
        {
            ask(about: model, estimate: estimate)
            return
        }
        if asksWhenShort, estimate != first
        {
            let short = await shortage(estimate)
            guard number == loadNumber else { return }
            if let short { return ask(about: model, estimate: estimate, short: short) }
        }
        expectedSeconds = expected(model, estimate)
        if again == nil, let withheld = FitCalculator.withheldChoice(info: info, budget: budget, choices: loadChoices(for: model.id, info: info))
        {
            appendLog("Localise: " + withheld.note)
        }

        let engine = estimate.companion?.engine ?? main
        let isMacsOwn = engine.id == self.engine?.id
        var capabilities = estimate.companion?.capabilities ?? (isMacsOwn ? engineCapabilities : .unknown)
        if capabilities == .unknown
        {
            capabilities = await Task.detached { EngineProcess.probe(engine) }.value
            guard number == loadNumber else { return }
            if isMacsOwn { engineCapabilities = capabilities }
        }
        if let failure = capabilities.failure
        {
            fail(failure, model: model)
            return
        }

        //A private port unless the user offers the server
        let host = again?.host ?? wantedHost
        let offered = again?.serverOffered ?? settings.serverExposed
        let port = offered ? again?.port ?? settings.serverPort : EngineProcess.freePort()
        if offered, !EngineProcess.portIsFree(port, host: host)
        {
            fail(EngineError.portInUse(port).localizedDescription, model: model)
            return
        }
        var options = again?.options ?? launchOptions(model: model, estimate: estimate, engine: main, port: port, blockCount: info.blockCount)
        options.port = port
        let layering = estimate.layering
        let (planned, known) = (estimate, info)

        let process = EngineProcess(engine: engine, options: options, capabilities: capabilities)
        process.onLog =
        { [weak self] line in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.appendLog(line) } }
        }
        process.onProgress =
        { [weak self] value in
            DispatchQueue.main.async
            {
                MainActor.assumeIsolated
                {
                    if case .loading(let id, _) = self?.loadState { self?.loadState = .loading(modelID: id, progress: value) }
                }
            }
        }
        process.onPhase =
        { [weak self, weak process] _ in
            DispatchQueue.main.async
            {
                MainActor.assumeIsolated
                {
                    guard let self, let process, self.process === process else { return }
                    self.engineReport = process.report
                }
            }
        }
        process.onExit =
        { [weak self, weak process] _ in
            DispatchQueue.main.async
            {
                MainActor.assumeIsolated
                {
                    //Only report an engine that dies in use. Stops and failed loads are handled elsewhere
                    guard let self, let process, self.process === process, !process.wasStopped, self.loadedModel != nil else { return }
                    self.endReplyAfterEngineDied()
                    var reason = process.ending(whileLoading: false) ?? "The engine stopped unexpectedly."
                    let log = process.tail(60)
                    self.remember(self.next(EngineFailure.kind(log: log), estimate: planned, info: known, id: model.id, message: reason, log: log, replying: true, pressed: pressed)?.failed, key: key)
                    var later = known
                    (later.past, later.tried) = (self.pastRuns.runs(key), [])
                    let then = self.plan(info: later, id: model.id)
                    if then.verdict != .tooBig, then.way != planned.way || then.contextLength != planned.contextLength || then.chipReadsFrom != planned.chipReadsFrom { reason += " Open it again and Localise will run it another way." }
                    process.cleanUpAfterExit()
                    self.process = nil
                    self.fail(reason, log: log, model: model, layering: layering)
                }
            }
        }
        self.process = process
        appendLog("Localise: starting \(engine.id): " + EngineArguments.commandLine(engine: engine, arguments: process.arguments))

        do
        {
            try process.start()
            let props = try await process.waitUntilReady()
            guard self.process === process, number == loadNumber else { return }
            //It can die just after saying it is ready
            if let ending = process.ending(whileLoading: true) { throw EngineError.stopped(reason: ending, log: process.tail(40)) }
            let report = process.report
            let loaded = LoadedModel(modelID: model.id, displayName: model.displayName,
                                     contextLength: props.contextLength > 0 ? props.contextLength : estimate.contextLength,
                                     estimate: estimate, host: host, port: port,
                                     loadSeconds: Date().timeIntervalSince(started), supportsTools: info.supportsTools,
                                     engineID: engine.id, options: options, serverOffered: offered,
                                     seesPictures: props.seesPictures ?? process.arguments.contains("--mmproj"),
                                     picturesProblem: picturesProblem(model: model, estimate: estimate, props: props), past: info.past, tried: info.tried, pressed: pressed)
            engineReport = report
            if again == nil { remember(after, key: key) }
            if estimate.verdict != .tooBig { pastRuns.opened(estimate, report: report, key: key) }
            planNotice = after?.kind.notice(name: name(of: model), opened: estimate)
            picturesLastSent = []
            pictureCutShort = false
            loadState = .loaded(loaded)
            loadStarted = nil
            settings.lastModelID = model.id
            settings.modelUse[model.id] = ModelUse(lastLoaded: Date(), seconds: loaded.loadSeconds, way: way(of: estimate, engineID: engine.id))
            startMemoryTimer()
            //A waiting message goes first and warms the engine up by itself
            if !settleWaiting(.loaded(seesPictures: loaded.seesPictures)) { warmUp(process) }
            if let on = report.layersOnCard, on < estimate.gpuLayers
            {
                appendLog("Localise: the engine put \(on) layers on the graphics card where \(estimate.gpuLayers) were asked for.")
            }
        }
        catch
        {
            guard self.process === process, number == loadNumber else { return }
            if error is CancellationError { return } //unload has already tidied up
            let log = process.tail(60)
            let killed = process.wasKilled
            process.stop()
            process.cleanUpAfterExit()
            self.process = nil
            await process.waitForExit()
            guard number == loadNumber else { return }
            //Ask for less, a few times at most
            let kind = EngineFailure.blamesLayering(error) ? EngineFailure.kind(log: log, killed: killed) : nil
            let next = again != nil ? nil : self.next(kind, estimate: estimate, info: info, id: model.id, message: error.localizedDescription, log: log,
                                                      crowded: after?.crowded ?? false, pressed: pressed)
            if let next, next.goesOn
            {
                await load(model, after: next.failed)
                return
            }
            //Try once more without the picture file
            if options.pictures != nil, EngineFailure.blamesLayering(error)
            {
                await load(model, force: true, again: again, blind: error.localizedDescription)
                return
            }
            remember(next?.failed ?? after, key: key)
            fail(error.localizedDescription, log: log, model: model, layering: EngineFailure.blamesLayering(error) ? layering : nil)
        }
    }

    //Whatever is loaded stays until the user answers
    private func ask(about model: LocalModel, estimate: LoadEstimate, short: MemoryShortage? = nil)
    {
        if let loadedModel { askedOver = loadedModel }
        loadStarted = nil
        loadState = .needsConfirmation(modelID: model.id, estimate: estimate, short: short)
        settleWaiting(.asking)
    }

    private func expected(_ model: LocalModel, _ estimate: LoadEstimate) -> Int?
    {
        guard let engine = estimate.companion?.engine ?? engine else { return nil }
        return ModelPicking.expectedSeconds(settings.modelUse[model.id], way: way(of: estimate, engineID: engine.id))
    }

    private func picturesProblem(model: LocalModel, estimate: LoadEstimate, props: EngineProps) -> String?
    {
        guard model.pictureReader != nil, props.seesPictures != true else { return nil }
        if let refused = picturesRefused[model.id] { return "The engine did not start with this model's picture file, so it was loaded without it. " + refused }
        if modelSettings(model.id).pictures == false { return "Pictures are switched off for this model." }
        if let left = estimate.picturesLeftOut { return left }
        if estimate.pictures == nil { return "This engine cannot read pictures." }
        return props.seesPictures == nil ? nil : "The engine took this model's picture file but says it cannot read pictures with it."
    }

    //Some engines are slow on the first request, so send a tiny one and ignore the answer
    private func warmUp(_ process: EngineProcess)
    {
        guard process.engine.manifest.warmUp?.value == true else { return }
        var request = URLRequest(url: process.baseURL.appendingPathComponent("v1/chat/completions"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = engineAPIKey, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.httpBody = ChatRequest.warmUp(systemPrompt: AppSettings.composeSystemPrompt(userPrompt: userSystemPrompt, skills: skillsSent),
                                              tools: toolsSent, extra: requestExtra)
        warmingUp = true
        Task
        {
            _ = try? await URLSession.shared.data(for: request)
            if self.process === process || self.process == nil { warmingUp = false }
        }
    }

    //Wait for the dropped connection to end the reply, or it is saved as if Stop was pressed
    private func endReplyAfterEngineDied()
    {
        guard live.message != nil, let reply = generation else { stopGenerating(); return }
        Task
        {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if generation == reply { stopGenerating() }
        }
    }

    func unload()
    {
        settleWaiting(.stopped)
        clearEngine()
    }

    private func clearEngine()
    {
        loadNumber += 1
        askedOver = nil
        stopGenerating()
        memoryTimer?.invalidate()
        memoryTimer = nil
        process?.stop()
        if process != nil { closingProcess = process }
        process = nil
        engineMemoryBytes = 0
        engineMemory = EngineProcess.Memory()
        loadStarted = nil
        loadState = .unloaded
    }

    private static let traceToTerminal = ProcessInfo.processInfo.environment["LOCALISE_ENGINE_TRACE"] == "1"
    static let LOG_LINES_SHOWN = 2000

    func appendLog(_ line: String)
    {
        engineLog.append(line)
        if engineLog.count > AppState.LOG_LINES_SHOWN { engineLog.removeFirst(engineLog.count - AppState.LOG_LINES_SHOWN) }
        if AppState.traceToTerminal { FileHandle.standardError.write(Data((line + "\n").utf8)) }
    }

    private func startMemoryTimer()
    {
        memoryTimer?.invalidate()
        readMemory()
        memoryTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true)
        { [weak self] _ in
            MainActor.assumeIsolated { self?.readMemory() }
        }
    }

    private func readMemory()
    {
        let memory = process?.memory() ?? EngineProcess.Memory()
        //Only redraw when the figure on screen changes
        func shown(_ memory: EngineProcess.Memory) -> [String] { [ByteText.string(memory.footprintBytes), ByteText.string(memory.residentBytes)] }
        guard shown(memory) != shown(engineMemory) else { return }
        engineMemory = memory
        engineMemoryBytes = memory.inUseBytes
    }

    //macOS leaves graphics memory out, so on a card this is the engine's own figure
    var memoryUse: MemoryUse?
    {
        guard let loaded = loadedModel else { return nil }
        let budget = budgetInUse
        let report = engineReport
        let process = engineMemory.inUseBytes
        if budget.unified || budget.processorOnly
        {
            let pool = loaded.estimate.pool(budget)
            let bytes = max(process, report.cardBytes + report.hostBytes)
            //macOS does not count parts of a file held in memory as the engine's own
            if [.fromDisk, .mostlyOnChip].contains(loaded.estimate.strategy) { return MemoryUse(bytes: pool.bytes, limit: pool.limit, onCard: false, estimated: true) }
            if bytes > 0 { return MemoryUse(bytes: bytes, limit: pool.limit, onCard: false, estimated: false) }
            return MemoryUse(bytes: pool.bytes, limit: pool.limit, onCard: false, estimated: true)
        }
        if report.cardBytes > 0 { return MemoryUse(bytes: report.cardBytes, limit: budget.gpuBytes, onCard: true, estimated: false) }
        if loaded.estimate.gpuBytes > 0 { return MemoryUse(bytes: loaded.estimate.gpuBytes, limit: budget.gpuBytes, onCard: true, estimated: true) }
        let measured = max(process, report.hostBytes)
        return MemoryUse(bytes: measured > 0 ? measured : loaded.estimate.ramBytes, limit: budget.ramLimitBytes, onCard: false, estimated: measured == 0)
    }

    var memorySummary: String?
    {
        guard loadedModel != nil, let use = memoryUse else { return nil }
        let parts = memoryPools.enumerated().map
        { index, pool in
            PlainWords.part(pool.bytes, of: pool.whole, about: pool.estimated) + (use.onCard && index == 1 ? " on the graphics card" : " of this Mac's memory")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }

    var placementSummary: String?
    {
        guard let loaded = loadedModel else { return nil }
        if !loaded.estimate.layoutName.isEmpty { return "\(loaded.estimate.layoutName): \(loaded.estimate.placement)" }
        if loaded.estimate.strategy == .fromDisk { return "Processor only, reading parts of the model from the SSD" }
        if loaded.estimate.strategy == .processorPreferred { return "Processor only, the faster layout for this model on this Mac" }
        if engineInUse?.usesGraphicsCard == false || loaded.estimate.strategy == .processorOnly { return "Processor only" }
        var text: String
        if let on = engineReport.layersOnCard, let total = engineReport.totalLayers
        {
            text = on >= total ? "All \(total) layers on the graphics card" : "\(on) of \(total) layers on the graphics card"
        }
        else
        {
            text = "\(loaded.estimate.gpuLayers) of \(loaded.estimate.totalLayers) layers on the graphics card"
        }
        if loaded.estimate.strategy == .expertsInMemory { text += ", experts in memory" }
        return text
    }

    var serverAddress: String?
    {
        guard let loaded = loadedModel else { return nil }
        return "http://\(loaded.host == "0.0.0.0" ? "localhost" : loaded.host):\(loaded.port)/v1"
    }

    var networkAddress: String?
    {
        guard let loaded = loadedModel, loaded.host == "0.0.0.0" else { return nil }
        return "http://\(ProcessInfo.processInfo.hostName):\(loaded.port)/v1"
    }

    var serverMatchesSettings: Bool
    {
        guard let loaded = loadedModel else { return false }
        let port = settings.serverExposed ? settings.serverPort : loaded.port
        return loaded.serverOffered == settings.serverExposed && loaded.port == port && loaded.host == wantedHost && loaded.options?.apiKey == wantedAPIKey
    }
}

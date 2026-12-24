import Foundation

//Uses the pretend engines of Tests/stub_engine.py. Its --make word and this test's variant must match

@MainActor
enum LayeringTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    private static func outcome(_ state: AppState) -> String
    {
        if let loaded = state.loadedModel { return "\(loaded.engineID), \(loaded.estimate.headline)" }
        if case .failed(let reason) = state.loadState { return reason }
        return "not loaded"
    }

    private static var record: [String]
    {
        let text = (try? String(contentsOf: AppInfo.dataFolder.appendingPathComponent("record.txt"), encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    static func run(_ state: AppState, variant: String) async
    {
        guard let model = state.models.first(where: { $0.fileName.hasPrefix("Stub-MoE") }) else
        {
            check(false, "the pretend model is there: make the data folder with Tests/stub_engine.py first")
            return
        }
        state.selectedModelID = model.id
        state.settings.perModel = [:]
        check(state.engine?.id == "main", "of three engines the main one is this Mac's: \(state.engine?.id ?? "none")")
        _ = await SelfTest.wait(20) { state.engineCapabilities != .unknown && state.otherEngineHelp.count == state.enginePool.companions(of: state.engine!).count }

        if variant == "out-of-memory" || variant == "unknown-kind"
        {
            await failing(state, model, helped: variant == "out-of-memory")
            state.unload()
            return
        }
        await state.load(model)
        check(state.loadedModel?.engineID == "main" && state.engineInUse?.id == "main", "Automatic loads on the main engine: \(outcome(state))")
        check(state.loadedModel?.estimate.layoutID == "processor", "with the main engine's default layering")
        check(!state.needsReload, "nothing to reload")
        guard state.loadedModel != nil else { return }
        state.newConversation()
        _ = await SelfTest.ask(state, "Hello")
        check(state.current?.messages.last?.content == "This reply came from main", "the main engine answered")

        switch variant
        {
        case "missing", "bad-help": await notOffered(state, model, variant)
        case "compute", "compute-once": await computeError(state, model, curedByRestart: variant == "compute-once")
        default: await switching(state, model, diesLoading: variant == "dies-loading")
        }
        state.unload()
        _ = await SelfTest.wait(5) { record.last?.hasSuffix("stopped") == true }
        print("      " + record.joined(separator: ", "))
    }

    //The pretend engine has no memory for more than 8,192 tokens, or does not know the model at all
    private static func failing(_ state: AppState, _ model: LocalModel, helped: Bool) async
    {
        let first = state.estimate(for: model)?.contextLength ?? 0
        await state.load(model)
        let starts = record.filter { $0 == "main started" }.count
        guard helped else
        {
            check(state.loadedModel == nil && outcome(state).contains("zebra9moe"), "said plainly: \(outcome(state))")
            check(starts == 1, "and not tried again, as no other way would help: \(starts)")
            return
        }
        let context = state.loadedModel?.estimate.contextLength ?? 0
        check(first > 8192 && context > 0 && context <= 8192, "it stepped down from \(first) to \(context): \(outcome(state))")
        check(state.planNotice != nil, "and says so: \(state.planNotice ?? "nothing")")
        check(starts > 1 && starts <= 1 + FailedLoad.MOST, "in \(starts) tries")
        check(!state.needsReload, "nothing to reload")
        state.unload()
        _ = await SelfTest.wait(5) { record.last == "main stopped" }
        let runs = PastRuns.load(from: PastRuns.file)
        check(runs.files.values.joined().contains { $0.failure == .memory }, "the failure is remembered")
        await state.load(model)
        check(state.loadedModel?.estimate.contextLength == context && record.filter { $0 == "main started" }.count == starts + 1, "the next time it opens at once: \(outcome(state))")
    }

    private static func notOffered(_ state: AppState, _ model: LocalModel, _ variant: String) async
    {
        let reason = variant == "missing" ? "which is not installed" : "which does not have the option --tier-mib"
        check(state.layouts(for: model).map(\.id) == ["processor", "steady"], "the layering is not offered")
        state.updateModelSettings(model.id) { $0.chooseLayering("tiered") }
        let note = state.estimate(for: model)?.notes.last ?? ""
        check(note == "Automatic is used, because Tiered needs the engine \"fast-second\", \(reason).", note)
        check(!state.needsReload, "a saved choice that falls back to Automatic asks for no reload")
        await state.load(model)
        check(state.loadedModel?.engineID == "main", "and loads on the main engine")
        check(state.engineLog.contains { $0.contains(reason) }, "the log says why")
    }

    //Must be loaded again once, and only once
    private static func computeError(_ state: AppState, _ model: LocalModel, curedByRestart: Bool) async
    {
        state.updateModelSettings(model.id) { $0.chooseLayering("tiered") }
        await state.load(model)
        check(state.loadedModel?.engineID == "fast-second", "the engine that will fail loaded: \(outcome(state))")
        let before = state.loadedModel?.options
        let first = state.process
        let kept = state.current?.messages.count ?? 0
        //Changed but not applied, so the model must come back as it was
        state.updateModelSettings(model.id) { $0.contextLength = 4096 }
        _ = await SelfTest.ask(state, "Will this work?")
        check(state.current?.messages.count == kept + 2 && state.current?.messages.last?.content == "This reply came ", "what had arrived is kept")
        _ = await SelfTest.wait(20) { state.loadedModel != nil && state.process !== first && state.current?.messages.last?.error == EngineRecovery.LOADED_AGAIN }
        check(state.loadedModel?.engineID == "fast-second" && state.process !== first, "the model was loaded again by itself: \(outcome(state))")
        check(first?.isRunning == false && record.suffix(3) == ["fast-second failed", "fast-second stopped", "fast-second started"], "the failed engine was stopped first")
        var after = state.loadedModel?.options
        after?.port = before?.port ?? 0
        check(before != nil && after == before, "with the same settings")
        check(state.needsReload, "what was chosen meanwhile still waits for a reload")
        check(state.current?.messages.last?.error == EngineRecovery.LOADED_AGAIN, "said in one sentence: \(state.current?.messages.last?.error ?? "")")
        check(ConversationStore().loadAll().first { $0.id == state.currentID }?.messages.last?.error == EngineRecovery.LOADED_AGAIN, "and saved with the chat")
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        check(!state.isGenerating && state.current?.messages.count == kept + 2 && record.last == "fast-second started", "the message is not sent again by itself")
        check(state.engineLog.contains { $0.contains("Compute error.") }, "the engine's last lines are still in the log")

        let second = state.process
        state.regenerate()
        _ = await SelfTest.wait(20) { !state.isGenerating && (curedByRestart || state.loadedModel == nil) }
        if curedByRestart
        {
            check(state.current?.messages.last?.content == "This reply came from fast-second" && state.current?.messages.last?.error == nil, "Retry works")
            check(state.process === second && !state.recovery.onTrial, "and the engine is trusted again")
            return
        }
        var reason = ""
        if case .failed(let text) = state.loadState { reason = text }
        check(reason.hasSuffix(EngineRecovery.GAVE_UP), "the second time it stops: \(reason)")
        check(state.lastFailure?.offersAutomatic == true && state.lastFailure?.log.isEmpty == false, "with the way back to Automatic and the engine's last lines")
        check(state.current?.messages.last?.error == EngineRecovery.CUT_SHORT, "the reply says it was cut short")
        _ = await SelfTest.wait(5) { record.last == "fast-second stopped" }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check(record.last == "fast-second stopped" && state.process == nil, "and nothing starts again by itself")
        state.returnToAutomaticLayering()
        _ = await SelfTest.wait(20) { state.loadedModel != nil }
        check(state.loadedModel?.engineID == "main", "back on Automatic and the main engine")
        state.regenerate()
        _ = await SelfTest.wait(20) { !state.isGenerating }
        check(state.current?.messages.last?.content == "This reply came from main", "the same chat goes on")
    }

    private static func switching(_ state: AppState, _ model: LocalModel, diesLoading: Bool) async
    {
        state.updateModelSettings(model.id) { $0.chooseLayering("steady") }
        check(state.needsReload, "choosing a layering on another engine makes a reload due")
        await state.load(model)
        check(state.loadedModel?.engineID == "steady-second" && state.engineInUse?.label == "Steady Metal", "loaded on the second engine: \(outcome(state))")
        check(!state.needsReload, "nothing to reload")
        check(state.budgetInUse.gpuBytes == 7000 * MemoryBudget.MEGABYTE && state.budget.gpuBytes == 300 * MemoryBudget.MEGABYTE, "its own card budget is used")
        check(record.suffix(3) == ["main started", "main stopped", "steady-second started"], "the first engine was gone before the second started")
        _ = await SelfTest.ask(state, "And now?")
        check(state.current?.messages.last?.content == "This reply came from steady-second", "the second engine answered in the same chat")

        state.updateModelSettings(model.id) { $0.chooseLayering("tiered") }
        check(state.needsReload, "from one second engine to another is a reload too")
        let kept = state.current?.messages.count ?? 0
        await state.load(model)
        if diesLoading { check(state.loadedModel == nil, "the experimental engine did not load") }
        else
        {
            check(state.loadedModel?.engineID == "fast-second", "the experimental engine loaded: \(outcome(state))")
            _ = await SelfTest.ask(state, "Will this work?")
            _ = await SelfTest.wait(10) { state.loadedModel == nil }
            let messages = state.current?.messages ?? []
            check(messages.count == kept + 2 && messages.last?.content == "This reply came ", "the chat and the part of the reply that arrived are kept")
            check(messages.last?.error != nil, "marked as cut off: \(messages.last?.error ?? "")")
            check(!state.isGenerating, "the chat is not left waiting")
        }
        var reason = ""
        if case .failed(let text) = state.loadState { reason = text }
        check(reason.hasPrefix("Tiered, which is experimental, failed. "), "said plainly: \(reason)")
        check(state.lastFailure?.offersAutomatic == true, "and the way back is offered")
        let starts = record.count
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check(record.count == starts && state.process == nil, "nothing starts again by itself")
        check(ConversationStore().loadAll().first { $0.id == state.currentID }?.messages.count == state.current?.messages.count, "the chat is on disk")

        state.returnToAutomaticLayering()
        _ = await SelfTest.wait(20) { state.loadedModel != nil }
        check(state.loadedModel?.engineID == "main" && state.modelSettings(model.id).layering == nil, "back on Automatic and the main engine")
        check(state.lastFailure == nil, "the failure is cleared")
        _ = await SelfTest.ask(state, "Still there?")
        check(state.current?.messages.last?.content == "This reply came from main", "the same chat goes on")
    }
}

import Foundation
import Combine

//Checks the app without a window, using the same AppState as the buttons
//Set LOCALISE_HOME to a scratch folder first, or it uses your real data

@MainActor
enum SelfTest
{
    static var failures = 0

    static func check(_ passed: Bool, _ what: String)
    {
        print(passed ? "PASS  \(what)" : "FAIL  \(what)")
        if !passed { failures += 1 }
    }

    static func run(arguments: [String]) async -> Int32
    {
        guard let command = arguments.first else
        {
            print("Usage: --self-test search|files|download|chat|ask|vision|features|filetool|picture-file|recover|layering ...")
            return 2
        }
        //These change the data folder, so they need a scratch one
        if ["chat", "features", "filetool", "picture-file"].contains(command) && (ProcessInfo.processInfo.environment["LOCALISE_HOME"] ?? "").isEmpty
        {
            print("Set LOCALISE_HOME to a scratch folder first. This self-test changes the data folder it runs in: the chat one replaces mcp.json and the skill switches, the picture-file one adds sample models, the features one adds chats and changes the model's settings.")
            return 2
        }
        let state = AppState()
        state.ignoreOtherApps() //Nobody is there to answer
        switch command
        {
        case "search": await search(state, query: arguments.dropFirst().joined(separator: " "))
        case "files": await files(state, repo: arguments.count > 1 ? arguments[1] : "")
        case "download": await download(state, repo: arguments.count > 1 ? arguments[1] : "", name: arguments.count > 2 ? arguments[2] : "")
        case "ask": await askOnce(state, prompt: arguments.dropFirst().joined(separator: " "))
        case "vision": await VisionTest.run(state, arguments: Array(arguments.dropFirst()))
        case "features": await FeatureTest.run(state, arguments: Array(arguments.dropFirst()))
        case "filetool": await FileToolTest.real(state)
        case "picture-file": await PictureFileTest.run(state, script: arguments.count > 1 ? arguments[1] : "")
        case "recover": await recover(state, prompt: arguments.dropFirst().joined(separator: " "))
        case "layering": await LayeringTest.run(state, variant: arguments.count > 1 ? arguments[1] : "")
        case "chat": await chat(state, stubScript: arguments.count > 1 ? arguments[1] : "", modelFilter: arguments.count > 2 ? arguments[2] : "")
        default:
            print("Unknown self-test: \(command)")
            return 2
        }
        state.shutDown()
        print(failures == 0 ? "\nSelf-test passed" : "\nSelf-test FAILED (\(failures))")
        return failures == 0 ? 0 : 1
    }

    //Waits without blocking the main thread
    static func wait(_ seconds: Double, until condition: () -> Bool) async -> Bool
    {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline
        {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    static func search(_ state: AppState, query: String) async
    {
        await state.search(query)
        check(state.searchError == nil && !state.searchResults.isEmpty, "search \"\(query)\" returned \(state.searchResults.count) repositories")
        for model in state.searchResults.prefix(8)
        {
            print("      \(model.id)  downloads \(model.downloads)\(model.gated ? "  (gated)" : "")")
        }
    }

    static func files(_ state: AppState, repo: String) async
    {
        await state.loadFiles(repo: repo)
        check(state.repoError == nil && !state.repoFiles.isEmpty, "\(repo) lists \(state.repoFiles.count) GGUF files")
        for file in state.repoFiles
        {
            let fit = state.fit(repo: repo, file: file)
            print("      \(file.id)  \(file.quantisation)  \(ByteText.string(file.size))  \(fit.label)")
        }
    }

    static func download(_ state: AppState, repo: String, name: String) async
    {
        await state.loadFiles(repo: repo)
        guard let file = state.repoFiles.first(where: { $0.name == name }) else
        {
            check(false, "\(name) exists in \(repo)")
            return
        }
        if state.isDownloaded(repo: repo, file: file)
        {
            check(true, "\(name) is already downloaded")
            return
        }
        let item = state.download(repo: repo, file: file)
        if item.files == nil
        {
            check(false, "the download of \(name) was accepted: \(item.state)")
            return
        }
        var lastPrinted = Date.distantPast
        let finished = await wait(1800)
        {
            if Date().timeIntervalSince(lastPrinted) > 5
            {
                lastPrinted = Date()
                print("      \(Int(item.fraction * 100))%  \(ByteText.string(item.receivedBytes)) of \(ByteText.string(item.totalBytes))  \(ByteText.string(Int64(item.bytesPerSecond)))/s")
            }
            if case .failed = item.state { return true }
            return item.state == .finished
        }
        check(finished && item.state == .finished, "downloaded \(name): \(item.state)")
        //A model in parts has a part number in its first file name
        check(state.models.contains { $0.fileName == name || $0.displayName + ".gguf" == name }, "\(name) shows in My Models after the download")
    }

    static func ask(_ state: AppState, _ text: String, pictures: [PreparedPicture] = [], approve: Bool = true) async -> (reply: [ChatMessage], updates: Int)
    {
        let before = state.current?.messages.count ?? 0
        var updates = 0
        let watcher = state.live.$message.sink { if $0 != nil { updates += 1 } }
        state.send(text, pictures: pictures)
        _ = await wait(600 + Double(text.count) / 50) //A very long text can take most of an hour
        {
            if state.pendingApproval != nil { state.resolveApproval(approve ? .allowOnce : .deny) }
            return !state.isGenerating
        }
        watcher.cancel()
        let messages = state.current?.messages ?? []
        return (Array(messages.dropFirst(before + 1)), updates)
    }

    static func describe(_ messages: [ChatMessage])
    {
        for message in messages
        {
            switch message.role
            {
            case .assistant:
                if let reasoning = message.reasoning { print("      [reasoning] \(reasoning.prefix(160).replacingOccurrences(of: "\n", with: " "))...") }
                for call in message.toolCalls ?? [] { print("      [tool call] \(call.name) \(call.arguments)") }
                if !message.content.isEmpty { print("      [assistant] \(message.content.replacingOccurrences(of: "\n", with: " "))") }
                if let error = message.error { print("      [error] \(error)") }
                if let stats = message.stats
                {
                    print(String(format: "      [stats] %.1f tok/sec, %d tokens, %.0f ms to first token, %@",
                                 stats.tokensPerSecond, stats.predictedTokens, stats.timeToFirstTokenMS, stats.stopReason))
                }
            case .tool:
                print("      [tool result] \(message.toolName ?? "") -> \(message.content.prefix(200).replacingOccurrences(of: "\n", with: " "))")
            default:
                break
            }
        }
    }

    static func askOnce(_ state: AppState, prompt: String) async
    {
        guard let model = state.selectedModel ?? state.models.first else
        {
            check(false, "a model is in the models folder")
            return
        }
        await state.load(model)
        guard state.loadedModel != nil else
        {
            check(false, "model loaded: \(state.loadState)")
            return
        }
        _ = await wait(20) { !state.mcpStates.contains { $0.status == .starting } }
        state.newConversation()
        let result = await ask(state, prompt)
        describe(result.reply)
        check(result.reply.contains { $0.role == .assistant && $0.error == nil }, "the model replied")
        state.unload()
    }

    //Makes a real engine fail once. The model must come back by itself
    static func recover(_ state: AppState, prompt: String) async
    {
        guard let model = state.selectedModel ?? state.models.first else { return check(false, "a model is in the models folder") }
        await state.load(model)
        guard let first = state.process else { return check(false, "the model loaded") }
        state.newConversation()
        describe(await ask(state, prompt).reply)
        let started = Date()
        let back = await wait(120) { state.loadedModel != nil && state.process !== first && state.current?.messages.last?.error == EngineRecovery.LOADED_AGAIN }
        check(back, String(format: "the model was loaded again by itself, %.0f s after the failure: \(state.current?.messages.last?.error ?? "no error")", Date().timeIntervalSince(started)))
        check(!first.isRunning, "the failed engine has gone")
        guard back else { return state.unload() }
        state.regenerate()
        _ = await wait(180) { !state.isGenerating }
        let last = state.current?.messages.last
        if let last { describe([last]) }
        check(last?.role == .assistant && last?.error == nil && last?.content.isEmpty == false, "Retry works")
        state.unload()
    }

    static func chat(_ state: AppState, stubScript: String, modelFilter: String) async
    {
        check(state.engine != nil, "an engine for \(EngineCatalogue.currentArch) was found: \(state.engine?.id ?? "none")")
        guard let model = state.models.first(where: { modelFilter.isEmpty || $0.id.contains(modelFilter) }) else
        {
            check(false, "a model is in the models folder")
            return
        }
        if let estimate = state.estimate(for: model)
        {
            print("      plan: context \(estimate.contextLength), \(estimate.gpuLayers)/\(estimate.totalLayers) layers on the graphics card, about \(ByteText.string(estimate.totalBytes)), \(estimate.verdict.label)")
            check(estimate.contextLength < (model.info?.contextLength ?? 0), "the planned context (\(estimate.contextLength)) is below the model's full window (\(model.info?.contextLength ?? 0))")
        }
        await state.load(model)
        guard let loaded = state.loadedModel else
        {
            check(false, "model loaded: \(state.loadState)")
            print(state.engineLog.suffix(15).joined(separator: "\n"))
            return
        }
        check(true, String(format: "loaded %@ in %.1f s, engine reports a context of %d", loaded.displayName, loaded.loadSeconds, loaded.contextLength))
        _ = await wait(3) { state.engineMemoryBytes > 0 }
        print("      engine memory in use: \(ByteText.string(state.engineMemoryBytes))")

        _ = state.saveMCP(text: MCPConfig.EMPTY_TEXT)
        state.settings.enabledSkills = []
        _ = await wait(10) { state.mcpStates.isEmpty } //Old servers stop in the background
        state.newConversation()
        check(state.activeTools.isEmpty && AppSettings.composeSystemPrompt(userPrompt: state.userSystemPrompt, skills: state.enabledSkills) == nil,
              "with nothing switched on, no tools and no system prompt are sent")
        let plain = await ask(state, "In one short sentence, what is the capital of France?")
        describe(plain.reply)
        let answer = plain.reply.last { $0.role == .assistant }
        check(answer?.content.lowercased().contains("paris") == true, "streamed chat answered")
        check(plain.updates >= 3, //The reply only lasts about 0.12 s, which is two updates
              "the reply arrived in pieces (\(plain.updates) screen updates)")
        check((answer?.stats?.tokensPerSecond ?? 0) > 0 && (answer?.stats?.timeToFirstTokenMS ?? 0) > 0, "speed figures came from the server's timings")

        let config = "{\"mcpServers\":{\"stub\":{\"command\":\"/usr/bin/python3\",\"args\":[\"\(stubScript)\"]}}}"
        check(state.saveMCP(text: config) == nil, "mcp.json saved")
        let running = await wait(20) { state.mcpStates.first?.status == .running }
        check(running, "stub MCP server running with \(state.mcpStates.first?.tools.count ?? 0) tools")
        state.newConversation()
        let tooled = await ask(state, "What is today's secret word? Use the secret word tool to find out, then tell me the word.")
        describe(tooled.reply)
        let called = tooled.reply.contains { $0.toolCalls?.contains { $0.name == "stub__secret_word" } == true }
        let result = tooled.reply.first { $0.role == .tool }
        check(called, "the model called stub__secret_word")
        check(result?.content.contains("tangerine-42") == true, "the stub server's result came back")
        check(tooled.reply.last?.content.lowercased().contains("tangerine") == true, "the final answer used the tool's result")

        state.newConversation()
        let denied = await ask(state, "Use the secret word tool and tell me the secret word.", approve: false)
        let refusal = denied.reply.first { $0.role == .tool }
        if refusal != nil
        {
            check(refusal?.denied == true && refusal?.content.contains("tangerine") == false, "a denied call returned no data")
        }
        else
        {
            print("      (the model did not call the tool this time, so the deny path was not exercised)")
        }

        _ = state.saveMCP(text: MCPConfig.EMPTY_TEXT)
        if !state.skills.contains(where: { $0.name == "order-code" })
        {
            _ = state.createSkill(name: "order-code", description: "Use when the user asks for the order code.",
                                  body: "The order code for today is KESTREL-7.\n\nReply with the order code and nothing else.")
        }
        state.setSkill("order-code", enabled: true)
        let prompt = AppSettings.composeSystemPrompt(userPrompt: state.userSystemPrompt, skills: state.enabledSkills) ?? ""
        check(prompt.contains("order-code") && !prompt.contains("KESTREL-7"), "the system prompt lists the skill but not its body")
        state.newConversation()
        let skilled = await ask(state, "What is the order code?")
        describe(skilled.reply)
        check(skilled.reply.contains { $0.toolCalls?.contains { $0.name == SkillPrompt.TOOL_NAME } == true }, "the model called load_skill")
        check(skilled.reply.last?.content.contains("KESTREL-7") == true, "the answer came from the skill's body")

        check(ConversationStore().loadAll().count >= 3, "conversations were saved to disk")
        state.unload()
        check(state.loadState == .unloaded, "model unloaded")
    }
}

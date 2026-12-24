import Foundation

struct ContextUsage: Equatable
{
    var used: Int
    var total: Int

    var fraction: Double { total > 0 ? min(Double(used) / Double(total), 1) : 0 }
    var level: ContextPolicy.Level { ContextPolicy.level(used: used, contextLength: total) }
}

@MainActor
extension AppState
{
    var current: Conversation?
    {
        conversations.first { $0.id == currentID }
    }

    func updateCurrent(_ change: (inout Conversation) -> Void)
    {
        if let currentID { update(currentID, change) }
    }

    private func update(_ chat: UUID, _ change: (inout Conversation) -> Void)
    {
        guard let index = conversations.firstIndex(where: { $0.id == chat }) else { return }
        change(&conversations[index])
        conversations[index].updated = Date()
        conversationStore.save(conversations[index])
    }

    @discardableResult
    func newConversation() -> Conversation
    {
        //Reuse an empty chat
        if let empty = conversations.first(where: { $0.messages.isEmpty })
        {
            currentID = empty.id
            return empty
        }
        let conversation = Conversation()
        conversations.insert(conversation, at: 0)
        currentID = conversation.id
        conversationStore.save(conversation)
        return conversation
    }

    func deleteConversation(_ id: UUID)
    {
        if id == generatingID { stopGenerating() }
        settleWaiting(.deleted(id))
        conversations.removeAll { $0.id == id }
        conversationStore.delete(id)
        schemasPutAway[id] = nil
        if currentID == id { currentID = conversations.first?.id }
    }

    func renameConversation(_ id: UUID, to title: String)
    {
        guard let index = conversations.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations[index].title = trimmed.isEmpty ? "New chat" : trimmed
        conversationStore.save(conversations[index])
    }

    func setSystemPrompt(_ text: String)
    {
        updateCurrent { $0.systemPrompt = text.isEmpty ? nil : text }
    }

    func setThinking(_ on: Bool)
    {
        updateCurrent { $0.thinkingOff = on ? nil : true }
    }

    func setThinkingLevel(_ word: String)
    {
        let usual = thinkingLevels?.usual
        updateCurrent
        {
            $0.thinkingOff = nil
            $0.thinkingLevel = word == usual ? nil : word
        }
    }

    //nil is Automatic
    func setThinkingLimit(_ choice: Int?)
    {
        updateCurrent { $0.thinkingLimit = choice }
    }

    var requestExtra: [String: JSONValue] { requestExtra(for: current) }

    func requestExtra(for chat: Conversation?) -> [String: JSONValue]
    {
        //Off goes alone, some templates refuse a chat that says both
        let extra = chat?.thinkingOff == true ? thinkingOffRequestBody ?? [:] : thinkingLevels?.request(chat?.thinkingLevel) ?? [:]
        return testExtra.isEmpty ? extra : extra.merging(testExtra) { own, _ in own }
    }

    var activeTools: [ToolSpec]
    {
        var tools = FileTools.specs(toolSettings.files) + mcp.toolSpecs()
        tools.append(contentsOf: SkillPrompt.tools(enabledSkills, limitTokens: toolSettings.resultLimitTokens))
        return tools
    }

    //Skill tools are added by the app, so they are not counted
    var toolsOn: Int { activeTools.count - SkillPrompt.tools(enabledSkills, limitTokens: toolSettings.resultLimitTokens).count }

    var chosenSampling: SamplingSettings { chosenSampling(for: current) }

    private func chosenSampling(for chat: Conversation?) -> SamplingSettings
    {
        let saved = loadedModel.map { modelSettings($0.modelID) } ?? ModelSettings()
        return SamplingSettings.chosen(chat: chat?.sampling, model: saved, app: settings)
    }

    func refreshSamplingDefaults() async
    {
        guard let loaded = loadedModel, let process else
        {
            samplingDefaults = nil
            return
        }
        if samplingDefaults?.modelID == loaded.modelID { return }
        samplingDefaults = nil
        var request = URLRequest(url: process.baseURL.appendingPathComponent("props"))
        request.timeoutInterval = 5
        if let key = engineAPIKey, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, _) = try? await URLSession.shared.data(for: request) else { return }
        guard loadedModel?.modelID == loaded.modelID else { return } //Another model was loaded meanwhile
        samplingDefaults = SamplingDefaults.decode(props: JSONValue.parse(data), modelID: loaded.modelID)
    }

    var generatingID: UUID?
    {
        isGenerating ? live.conversationID ?? generatingConversation : nil
    }

    //In characters. Stops one saved tool result filling the whole context
    var toolResultLimit: Int?
    {
        guard let context = loadedModel?.contextLength, context > 0 else { return nil }
        return max(context, 2000)
    }

    var contextUsage: ContextUsage?
    {
        guard let total = loadedModel?.contextLength, total > 0 else { return nil }
        if isGenerating, live.conversationID == currentID, live.figures.contextTokens > 0 { return ContextUsage(used: live.figures.contextTokens, total: total) }
        guard let conversation = current, conversation.countStale != true, let used = conversation.contextTokens else { return nil }
        return ContextUsage(used: used, total: total)
    }

    //Returns false when nothing was sent, so the message box keeps its text
    @discardableResult
    func send(_ text: String, pictures: [PreparedPicture] = [], documents: [PreparedDocument] = [], to waitedIn: UUID? = nil) -> Bool
    {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !pictures.isEmpty || !documents.isEmpty, !isGenerating, loadedModel != nil else { return false }
        if waitedIn == nil, current == nil { newConversation() }
        guard let chat = waitedIn ?? currentID, let there = conversations.first(where: { $0.id == chat }), schemaProblem(in: there) == nil,
              let saved = keep(pictures, in: chat), let texts = keep(documents, in: chat) else { return false }
        update(chat)
        { conversation in
            if conversation.messages.isEmpty { conversation.title = Conversation.title(from: trimmed, pictures: saved, documents: texts) }
            conversation.messages.append(ChatMessage(role: .user, content: trimmed, pictures: saved, documents: texts))
        }
        generate(in: chat)
        return true
    }

    private func keep(_ pictures: [PreparedPicture], in chat: UUID) -> [ChatPicture]?
    {
        do { return try pictures.map { try conversationStore.pictures.save($0, in: chat) } }
        catch
        {
            pictureNotice = "The picture could not be saved with the chat, so nothing was sent: \(error.localizedDescription)"
            return nil
        }
    }

    private func keep(_ documents: [PreparedDocument], in chat: UUID) -> [ChatDocument]?
    {
        do { return try documents.map { try conversationStore.documents.save($0, tokens: tokens(of: $0), in: chat) } }
        catch
        {
            documentNotice = "The document could not be saved with the chat, so nothing was sent: \(error.localizedDescription)"
            return nil
        }
    }

    //The old reply is kept as an earlier version
    func regenerate()
    {
        guard canAskAgain, let conversation = current,
              let lastUser = conversation.messages.last(where: { $0.role == .user }) else { return }
        updateCurrent
        { conversation in
            conversation.startNewVersion(of: lastUser.id, newContent: nil)
            conversation.countStale = true
        }
        generate()
    }

    //Keeps the old text and what followed as an earlier version. nil leaves pictures or documents alone
    func edit(messageID: UUID, newText: String, pictures: [ChatPicture]? = nil, documents: [ChatDocument]? = nil)
    {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isGenerating, schemaProblem == nil, let conversation = current, let message = conversation.messages.first(where: { $0.id == messageID }),
              !trimmed.isEmpty || !(pictures ?? message.pictures ?? []).isEmpty || !(documents ?? message.documents ?? []).isEmpty,
              conversation.messages.contains(where: { $0.id == messageID && $0.role == .user }) else { return }
        updateCurrent
        { conversation in
            conversation.startNewVersion(of: messageID, newContent: trimmed, newPictures: pictures, newDocuments: documents)
            conversation.countStale = true
        }
        if loadedModel != nil { generate() }
    }

    func showVersion(_ index: Int, of messageID: UUID)
    {
        guard !isGenerating else { return }
        updateCurrent
        { conversation in
            if conversation.showVersion(index, of: messageID) { conversation.countStale = true }
        }
    }

    //The oldest turns stay on screen but are not sent. False when there is nothing to leave out
    @discardableResult
    func leaveOutOldest() -> Bool
    {
        guard !isGenerating, let conversation = current else { return false }
        let overflow = conversation.messages.last { $0.overflow != nil }?.overflow
        let contextLength = loadedModel?.contextLength ?? overflow?.contextLength ?? settings.preferredContext
        let sent = conversation.sentMessages
        guard let cut = ContextPolicy.cut(messages: sent, contextLength: contextLength) else { return false }
        updateCurrent
        { conversation in
            conversation.firstSentID = sent[cut].id
            conversation.countStale = true
        }
        return true
    }

    var canLeaveOutOldest: Bool
    {
        guard let conversation = current else { return false }
        return conversation.sentMessages.dropFirst().contains { $0.role == .user }
    }

    func sendEverythingAgain()
    {
        guard !isGenerating else { return }
        updateCurrent
        { conversation in
            conversation.firstSentID = nil
            conversation.countStale = true
        }
    }

    //Keeps what has arrived
    func stopGenerating()
    {
        generation?.cancel()
        resolveApproval(.deny)
    }

    private func generate(in chat: UUID? = nil)
    {
        guard let loaded = loadedModel, let process, let conversation = conversations.first(where: { $0.id == chat ?? currentID }) else { return }
        let conversationID = conversation.id
        let history = conversation.sentMessages
        let format = conversation.replyFormat
        let tools = toolsSent(in: conversation)
        let skillsNow = skillsSent(in: conversation)
        let systemPrompt = AppSettings.composeSystemPrompt(userPrompt: userSystemPrompt(for: conversation), skills: skillsNow)
        let sampling = chosenSampling(for: conversation)
        let baseURL = process.baseURL
        let apiKey = engineAPIKey //The app's own requests need the key too
        let limit = toolResultLimit
        let extra = requestExtra(for: conversation)
        let thinking = thinkingLimit(for: conversation)
        //Files are read later, off the main thread
        let store = conversationStore.pictures
        let documents = conversationStore.documents
        let sizes = loaded.pictureSizes
        let address: ((ChatPicture) -> String?)? = loaded.seesPictures ? { store.address(of: $0, in: conversationID, sizes: sizes) } : nil
        let sent = loaded.seesPictures ? history.flatMap { $0.pictures ?? [] }.map { "\($0.id) \($0.fullDetail == true)" } : []
        live.picturesToRead = sent.filter { !picturesLastSent.contains($0) }.count
        picturesLastSent = sent
        live.finishingPicture = pictureCutShort && live.picturesToRead == 0
        pictureCutShort = false
        isGenerating = true
        generatingConversation = conversationID
        lastReply = nil
        noteRead(conversation)

        //Runs in the background and reports back here on the main thread, in order
        let hooks = ChatHooks(
            onEvent:
            { [weak self] event in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handle(event, conversationID: conversationID) } }
            },
            approve:
            { [weak self] call in
                await self?.approve(call) ?? .deny
            },
            execute:
            { [weak self] call in
                await self?.execute(call, skills: skillsNow) ?? ToolOutcome(text: "The app closed.", isError: true)
            })

        generation = Task
        { [weak self] in
            let history = await documents.filled(history, in: conversationID)
            await ChatRunner.run(baseURL: baseURL, apiKey: apiKey, modelName: loaded.displayName, systemPrompt: systemPrompt,
                                 history: history, tools: tools, sampling: sampling, format: format, toolResultLimit: limit, extra: extra, thinking: thinking, address: address, hooks: hooks)
            //Queued behind the last event, so the final message is saved before the chat is idle
            DispatchQueue.main.async
            {
                MainActor.assumeIsolated
                {
                    self?.finishGeneration()
                    self?.recoverIfNeeded(from: process, conversationID: conversationID)
                }
            }
        }
    }

    private func handle(_ event: ChatEvent, conversationID: UUID)
    {
        switch event
        {
        case .started(let message):
            live.begin(message, in: conversationID)
        case .delta(_, let content, let reasoning):
            live.append(content: content, reasoning: reasoning)
        case .reading(let progress):
            live.reading = LiveReading(progress: progress, at: Date(), first: live.reading?.first ?? (progress.done > 0 ? progress : nil))
        case .context(_, let tokens):
            live.setContext(tokens)
        case .toolCalls(_, let calls):
            live.setToolCalls(calls)
        case .finished(var message):
            message.thoughtSeconds = live.thoughtSeconds(of: message)
            if message.isEmptyReply, message.error == nil { pictureCutShort = live.picturesToRead > 0 || live.finishingPicture }
            live.end()
            lastReply = (message, false)
            if message.error == nil { _ = recovery.step(after: message, engineFailed: false) }
            learnSpeed(message.stats)
            //Stopped before the first token, so there is nothing to keep
            let empty = message.isEmptyReply && (message.reasoning ?? "").isEmpty && message.error == nil
            if !empty { append(message, to: conversationID) }
            if message.isEmptyReply { picturesLastSent = [] } //Perhaps stopped before the engine read them
        case .toolResult(let message):
            append(message, to: conversationID)
        case .engineFailed(let message):
            lastReply = (message, true)
        }
    }

    func setError(_ text: String, on messageID: UUID, in conversationID: UUID)
    {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }),
              let place = conversations[index].messages.firstIndex(where: { $0.id == messageID }) else { return }
        conversations[index].messages[place].error = text
        conversationStore.save(conversations[index])
    }

    private func append(_ message: ChatMessage, to conversationID: UUID)
    {
        guard let index = conversations.firstIndex(where: { $0.id == conversationID }) else { return }
        conversations[index].messages.append(message)
        if message.stats?.contextTokens != nil { conversations[index].countStale = promptStands(conversations[index]) ? nil : true }
        conversations[index].updated = Date()
        conversationStore.save(conversations[index])
    }

    func keepScreen()
    {
        screenKeeper.update(writing: isGenerating, waitingForYou: pendingApproval != nil)
    }

    private func finishGeneration()
    {
        live.reset()
        isGenerating = false
        generation = nil
        generatingConversation = nil
    }

    private func execute(_ call: ToolCall, skills: [Skill]) async -> ToolOutcome
    {
        //Checked again here, where the tool really runs
        guard let arguments = ToolArguments.parse(call.arguments) else { return ToolOutcome(text: ToolArguments.PROBLEM, isError: true) }
        if FileTools.handles(call.name, settings: toolSettings.files) { return await runFile(call) }
        //Small models sometimes call a skill by its own name
        if SkillPrompt.handles(call.name) || (mcp.lookup(call.name) == nil && SkillPrompt.handles(call.name, skills: skills))
        {
            return SkillPrompt.run(tool: call.name, arguments: call.arguments, skills: skills, limitTokens: toolSettings.resultLimitTokens)
        }
        guard let target = mcp.lookup(call.name) else
        {
            return ToolOutcome(text: "There is no tool called \"\(call.name)\".", isError: true)
        }
        return await mcp.call(server: target.server, tool: target.tool, arguments: arguments)
    }
}

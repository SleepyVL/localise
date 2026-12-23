import Foundation

//In order, the first one with a value wins
enum SamplingSource
{
    case chat
    case model
    case app
    case file //The model's own, so nothing is sent
    case unknown //No engine running to ask
}

@MainActor
extension AppState
{
    //Changes the chat if it has its own value or a preset, otherwise the model. nil clears it
    func setSampling(_ key: SamplingKey, _ value: Double?, for modelID: String)
    {
        let value = key.within(value)
        if let chat = current, chat.sampling?[key] != nil || (chat.preset != nil && value != nil)
        {
            if chat.sampling?[key] == value { return } //A slider sends the same value many times
            updateCurrent
            { chat in
                var sampling = chat.sampling ?? SamplingSettings()
                sampling[key] = value
                chat.sampling = sampling == SamplingSettings() ? nil : sampling
            }
        }
        else if modelSettings(modelID).sampling[key] != value
        {
            updateModelSettings(modelID) { $0.sampling[key] = value }
        }
    }

    //The chat's own values first, then the model's
    func samplingToReset(for modelID: String) -> [SamplingKey]
    {
        let ofChat = SamplingKey.allCases.filter { current?.sampling?[$0] != nil }
        return ofChat.isEmpty ? SamplingKey.allCases.filter { modelSettings(modelID).sampling[$0] != nil } : ofChat
    }

    func samplingInEffect(_ key: SamplingKey, for modelID: String) -> (value: Double?, source: SamplingSource)
    {
        if let value = key.within(current?.sampling?[key]) { return (value, .chat) }
        if let value = key.within(modelSettings(modelID).sampling[key]) { return (value, .model) }
        if let value = key.within(SamplingSettings.chosen(model: ModelSettings(), app: settings)[key]) { return (value, .app) }
        //Only known for the loaded model
        if loadedModel?.modelID == modelID, samplingDefaults?.modelID == modelID, let value = samplingDefaults?[key] { return (value, .file) }
        return (nil, .unknown)
    }

    //nil when the temperature was set by hand
    var replyStyle: ReplyStyle?
    {
        let (value, source) = samplingInEffect(.temperature, for: selectedModel?.id ?? "")
        return ReplyStyle.of(sent: source == .file || source == .unknown ? nil : value)
    }

    //Only changes the open chat
    func setStyle(_ style: ReplyStyle)
    {
        if current == nil { newConversation() }
        let wanted = style.applied(to: current?.sampling)
        if wanted != current?.sampling { updateCurrent { $0.sampling = wanted } }
    }

    var modelDecidesStyle: Bool
    {
        let model = selectedModel.map { modelSettings($0.id) } ?? ModelSettings()
        return SamplingSettings.chosen(model: model, app: settings).temperature == nil
    }

    func memoryLengths(for model: LocalModel) -> ChatMemoryLengths?
    {
        guard let info = model.info, let usual = automaticPlan(for: model) else { return nil }
        let (budget, preferred) = (budget, settings.preferredContext)
        var choices = loadChoices(for: model.id, info: info)
        return ChatMemoryLengths(normal: usual.contextLength, limit: max(info.contextLength, FitCalculator.MINIMUM_CONTEXT))
        { length in
            choices.contextLength = length
            let verdict = FitCalculator.plan(info: info, budget: budget, preferredContext: preferred, choices: choices).verdict
            return verdict == .fitsOnGPU || verdict != .tooBig && verdict == usual.verdict
        }
    }

    //Only takes effect once the model is opened again
    func setMemory(_ memory: ChatMemory, for model: LocalModel)
    {
        guard let lengths = memoryLengths(for: model), lengths.offers(memory) else { return }
        let wanted = lengths.length(memory)
        if modelSettings(model.id).contextLength != wanted { updateModelSettings(model.id) { $0.contextLength = wanted } }
    }

    var jsonOnly: Bool { current?.replyFormat != nil }

    func schemaProblem(in chat: Conversation?) -> String? { schemaCheck(in: chat)?.problem }

    //Kept, because many views ask for it
    func schemaCheck(in chat: Conversation?) -> SchemaCheck?
    {
        guard let format = chat?.replyFormat, format.schema != nil else { return nil }
        if let known = checkedSchema, known.format == format { return known.check }
        let check = format.check
        checkedSchema = (format, check)
        return check
    }

    var schemaProblem: String? { schemaProblem(in: current) }

    var canAskAgain: Bool { !isGenerating && loadedModel != nil && schemaProblem == nil }

    //Turning it back on brings back the old schema
    func setJSONOnly(_ on: Bool)
    {
        guard on != jsonOnly else { return }
        if current == nil { newConversation() }
        guard let chat = current else { return }
        if !on { schemasPutAway[chat.id] = chat.replyFormat?.schema }
        let schema = on ? schemasPutAway[chat.id] : nil
        let otherTools = !activeTools.isEmpty || !enabledSkills.isEmpty
        updateCurrent
        { chat in
            chat.replyFormat = on ? ReplyFormat(schema: schema) : nil
            if otherTools, !chat.messages.isEmpty { chat.countStale = true } //The engine's count was with different tools
        }
    }

    func setSchema(_ text: String)
    {
        guard let chat = current, chat.replyFormat != nil, chat.replyFormat?.schema ?? "" != text else { return }
        updateCurrent { $0.replyFormat = ReplyFormat(schema: text.isEmpty ? nil : text) }
    }

    //The engine cannot use tools and keep to JSON at the same time
    func toolsSent(in chat: Conversation?) -> [ToolSpec] { chat?.replyFormat == nil ? activeTools : [] }
    func skillsSent(in chat: Conversation?) -> [Skill] { chat?.replyFormat == nil ? enabledSkills : [] }

    var toolsSent: [ToolSpec] { toolsSent(in: current) }
    var skillsSent: [Skill] { skillsSent(in: current) }
}

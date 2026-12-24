import Foundation

@MainActor
extension AppState
{
    func modelSettings(_ id: String) -> ModelSettings
    {
        settings.perModel[id] ?? ModelSettings()
    }

    //Settings left on automatic are not saved
    func updateModelSettings(_ id: String, _ change: (inout ModelSettings) -> Void)
    {
        let before = modelSettings(id)
        var saved = before
        change(&saved)
        if saved == ModelSettings() { settings.perModel.removeValue(forKey: id) }
        else { settings.perModel[id] = saved }
        if saved.loadChoices != before.loadChoices { forgetFailures(id) }
    }

    var userSystemPrompt: String { userSystemPrompt(for: current) }

    //The chat's own prompt, then the model's, then the default
    func userSystemPrompt(for chat: Conversation?) -> String
    {
        if let own = chat?.systemPrompt { return own }
        if let id = loadedModel?.modelID, let saved = modelSettings(id).systemPrompt, !saved.isEmpty { return saved }
        return settings.systemPrompt
    }
}

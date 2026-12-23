import SwiftUI
import AppKit
import UniformTypeIdentifiers

//A chat gets a copy of a preset's values, so changing a preset never changes a chat

enum PresetDialog: Identifiable, Equatable
{
    case save(name: String)
    case rename(Preset)
    case delete(Preset)
    case replace(with: Preset?) //Would lose changes made in the chat. nil is None

    var id: String
    {
        switch self
        {
        case .save: return "save"
        case .rename(let preset): return "rename \(preset.id)"
        case .delete(let preset): return "delete \(preset.id)"
        case .replace(let preset): return "replace \(preset?.id.uuidString ?? "")"
        }
    }
}

struct ReadMark: Equatable
{
    var prompt: String
    var level: [String: JSONValue]
    var tools: Bool //JSON only leaves all tools out
}

@MainActor
extension AppState
{
    var currentPreset: Preset?
    {
        guard let id = current?.preset?.id else { return nil }
        return presets.first { $0.id == id }
    }

    var presetStanding: PresetStanding?
    {
        PresetStanding.of(current, presets: presets, usualLevel: thinkingLevels?.usual)
    }

    private var usualPrompt: String { userSystemPrompt(for: nil) }

    //nil goes back to no preset. Asks first if changes would be lost
    func pickPreset(_ preset: Preset?, sure: Bool = false)
    {
        if current == nil
        {
            if preset == nil { return }
            newConversation()
        }
        guard let chat = current, preset != nil || chat.preset != nil else { return }
        if !sure, presetStanding?.edited == true, preset.map({ !chat.presetValues.matches($0.values, usualLevel: thinkingLevels?.usual) }) ?? true
        {
            presetDialog = .replace(with: preset)
            return
        }
        if readMarks[chat.id] == nil, !chat.messages.isEmpty { noteRead(chat) }
        let usual = usualPrompt
        updateCurrent { $0.pick(preset, usualPrompt: usual) }
        presetNotice = nil
    }

    func putPresetBack()
    {
        guard let link = current?.preset else { return }
        pickPreset(currentPreset ?? Preset(id: link.id, name: link.name, values: link.values))
    }

    //What the next message is sent with, wherever each value was set
    var valuesInUse: PresetValues
    {
        var values = current?.presetValues ?? PresetValues()
        let prompt = userSystemPrompt
        values.systemPrompt = prompt.isEmpty ? nil : prompt
        let saved = (loadedModel?.modelID ?? selectedModelID).map { modelSettings($0) } ?? ModelSettings()
        values.sampling = SamplingSettings.chosen(chat: current?.sampling, model: saved, app: settings)
        return values.tidy
    }

    var presetUnheeded: String?
    {
        guard let chat = current, chat.preset != nil, let loaded = loadedModel else { return nil }
        let template = models.first { $0.id == loaded.modelID }?.info?.chatTemplate
        return PresetWords.unheeded(chat.presetValues, model: name(of: loaded), thinks: ChatTemplate.thinks(template), levels: thinkingLevels,
                                    canSwitch: canSwitchThinking, canLimit: canLimitThinking)
    }

    private func mark(_ chat: Conversation) -> ReadMark
    {
        ReadMark(prompt: userSystemPrompt(for: chat).trimmingCharacters(in: .whitespacesAndNewlines),
                 level: chat.thinkingOff == true ? [:] : thinkingLevels?.request(chat.thinkingLevel) ?? [:],
                 tools: !toolsSent(in: chat).isEmpty || !skillsSent(in: chat).isEmpty)
    }

    func noteRead(_ chat: Conversation)
    {
        readMarks[chat.id] = mark(chat)
    }

    func promptStands(_ chat: Conversation) -> Bool
    {
        readMarks[chat.id].map { let now = mark(chat); return $0.prompt == now.prompt && $0.tools == now.tools } ?? true
    }

    //Only for a long chat, where reading it again takes time
    var rereadNote: String?
    {
        guard !isGenerating, let chat = current, let read = readMarks[chat.id] else { return nil }
        let now = mark(chat)
        if now == read { return nil }
        let tokens = chat.contextTokens ?? ThinkingLimit.roughlyUsed(systemPrompt: now.prompt, history: chat.sentMessages, tools: [])
        return tokens >= ReadingProgress.WORTH_SAYING ? PresetWords.reading(tokens: tokens, prompt: now.prompt != read.prompt, tools: now.tools != read.tools) : nil
    }

    func refreshPresets()
    {
        let listing = presetStore.list()
        if presets != listing.presets { presets = listing.presets }
        if presetProblems != listing.problems { presetProblems = listing.problems }
    }

    //Returns what is wrong, or nil
    func savePreset(name: String) -> String?
    {
        do
        {
            let preset = try presetStore.create(name: name, values: valuesInUse)
            refreshPresets()
            if current == nil { newConversation() }
            updateCurrent { $0.hold(preset) }
            presetNotice = nil
            return nil
        }
        catch
        {
            refreshPresets()
            return error.localizedDescription
        }
    }

    func updatePreset()
    {
        guard let chat = current, let preset = currentPreset else { return }
        do
        {
            let updated = try presetStore.update(preset, values: chat.presetValues)
            updateCurrent { $0.hold(updated) }
            presetNotice = nil
        }
        catch { presetNotice = error.localizedDescription }
        refreshPresets()
    }

    func renamePreset(_ preset: Preset, to name: String) -> String?
    {
        defer { refreshPresets() }
        do
        {
            let renamed = try presetStore.rename(latest(preset), to: name)
            //The chat's own copy of the name, for when the preset is gone
            for index in conversations.indices where conversations[index].preset?.id == renamed.id
            {
                conversations[index].preset?.name = renamed.name
                conversationStore.save(conversations[index])
            }
            return nil
        }
        catch { return error.localizedDescription }
    }

    //The file may have been read again while a form was open
    private func latest(_ preset: Preset) -> Preset
    {
        presets.first { $0.id == preset.id } ?? preset
    }

    func chatsUsing(_ preset: Preset) -> Int
    {
        conversations.filter { $0.preset?.id == preset.id }.count
    }

    func deletePreset(_ preset: Preset)
    {
        do
        {
            refreshPresets()
            try presetStore.delete(latest(preset))
            presetNotice = nil
        }
        catch { presetNotice = error.localizedDescription }
        refreshPresets()
    }

    func importPresets(_ files: [URL])
    {
        var words: [String] = []
        for file in files
        {
            do { words.append(try presetStore.importFile(file)) }
            catch { words.append(error.localizedDescription) }
        }
        presetNotice = words.isEmpty ? nil : words.joined(separator: "\n")
        refreshPresets()
    }

    func choosePresetFiles()
    {
        showPresetPanel()
        let panel = NSOpenPanel()
        panel.title = "Import presets"
        panel.message = "Choose preset files that were exported from \(AppInfo.name)."
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        importPresets(panel.urls)
    }

    func exportPreset(_ preset: Preset)
    {
        let panel = NSSavePanel()
        panel.title = "Export \(PresetWords.short(preset.name))"
        panel.message = "The file holds the preset's instructions as plain text."
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = PresetStore.fileName(preset.name) + ".json"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        do
        {
            try presetStore.export(preset, to: file)
            presetNotice = nil
        }
        catch { presetNotice = error.localizedDescription }
    }

    func showPresetPanel()
    {
        closePicker()
        if screen != .chat { screen = .chat }
        settings.showAdvanced = true
        wantsPresets = true
        if !inspectorVisible { togglePanel(.inspector) }
    }

    func openPresetMenu()
    {
        showPresetPanel()
        Task
        { @MainActor in
            for _ in 0..<20 where wantsPresets || !PresetMenu.shared.canOpen { try? await Task.sleep(nanoseconds: 20_000_000) }
            PresetMenu.shared.open(self)
        }
    }
}

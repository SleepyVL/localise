import Foundation

//Every field has a default, so an older file with fields missing still loads

//nil means it is worked out automatically
struct ModelSettings: Codable, Equatable
{
    var contextLength: Int?
    var gpuLayers: Int?
    var flashAttention: Bool?
    var cpuExpertLayers: Int?
    var drafting: Bool?
    var layering: String?
    var pictures: Bool?
    var temperature: Double?
    var topP: Double?
    var topK: Int?
    var minP: Double?
    var repeatPenalty: Double?
    var systemPrompt: String?
}

extension ModelSettings
{
    //The finer controls go back to Auto, or they would override the layering
    mutating func chooseLayering(_ id: String?)
    {
        layering = id
        gpuLayers = nil
        cpuExpertLayers = nil
    }

    //The ones that change how a model is opened
    var loadChoices: ModelSettings
    {
        var result = ModelSettings()
        (result.contextLength, result.gpuLayers, result.flashAttention, result.cpuExpertLayers) = (contextLength, gpuLayers, flashAttention, cpuExpertLayers)
        (result.drafting, result.layering, result.pictures) = (drafting, layering, pictures)
        return result
    }

    var withoutLoadChoices: ModelSettings
    {
        var plain = ModelSettings()
        (plain.temperature, plain.topP, plain.systemPrompt) = (temperature, topP, systemPrompt)
        (plain.topK, plain.minP, plain.repeatPenalty) = (topK, minP, repeatPenalty)
        return plain
    }

    var sampling: SamplingSettings
    {
        get { SamplingSettings(temperature: temperature, topP: topP, topK: topK, minP: minP, repeatPenalty: repeatPenalty) }
        set
        {
            (temperature, topP) = (newValue.temperature, newValue.topP)
            (topK, minP, repeatPenalty) = (newValue.topK, newValue.minP, newValue.repeatPenalty)
        }
    }

    var hasLoadChoices: Bool { self != withoutLoadChoices }
}

struct AppSettings: Codable, Equatable
{
    var forceDark = false
    var preferredContext = AppSettings.PREFERRED_CONTEXT
    var temperature: Double? //nil sends nothing, so the model's own default is used
    var topP: Double?
    var samplingFormat = AppSettings.SAMPLING_FORMAT
    var systemPrompt = ""
    var lastModelID: String?
    var engineID: String?
    var perModel: [String: ModelSettings] = [:]
    var enabledSkills: [String] = []
    var alwaysAllowedTools: [String] = [] //"server:tool"
    var serverExposed = false
    var serverPort = 8642
    var serverOnNetwork = false
    var serverAPIKey = "" //Empty means no key is asked for
    var threads: Int? //nil uses this Mac's fast cores
    var showInspector = false
    var showAdvanced = false
    var showFigures = false
    var layoutFormat = AppSettings.LAYOUT_FORMAT
    var modelUse: [String: ModelUse] = [:]
    var modelOrder = ModelOrder.recent
    var settingsBeforeOpening = true
    var checksForUpdates = true
    var skippedVersion = "" //A newer version that was put away
    var lastVersion = AppInfo.version //The one whose changes were last shown
    var contextFormat = AppSettings.CONTEXT_FORMAT

    static let LAYOUT_FORMAT = 2
    static let PREFERRED_CONTEXT = 16384 //A model that thinks can use 8,192 before it answers
    static let CONTEXT_FORMAT = 2
    static let OLD_PREFERRED_CONTEXT = 8192
    static let SAMPLING_FORMAT = 2
    static let OLD_TEMPERATURE = 0.7
    static let OLD_TOP_P = 0.95

    init()
    {
    }

    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AppSettings()
        forceDark = try container.decodeIfPresent(Bool.self, forKey: .forceDark) ?? defaults.forceDark
        preferredContext = try container.decodeIfPresent(Int.self, forKey: .preferredContext) ?? defaults.preferredContext
        //The old default in an older file means it was never touched
        if try container.decodeIfPresent(Int.self, forKey: .contextFormat) == nil, preferredContext == AppSettings.OLD_PREFERRED_CONTEXT
        {
            preferredContext = defaults.preferredContext
        }
        //Older files always held 0.7 and 0.95, so those two values mean never touched
        let unsetAllowed = (try container.decodeIfPresent(Int.self, forKey: .samplingFormat) ?? 1) >= AppSettings.SAMPLING_FORMAT
        temperature = try container.decodeIfPresent(Double.self, forKey: .temperature)
        topP = try container.decodeIfPresent(Double.self, forKey: .topP)
        if !unsetAllowed
        {
            if temperature == AppSettings.OLD_TEMPERATURE { temperature = nil }
            if topP == AppSettings.OLD_TOP_P { topP = nil }
        }
        systemPrompt = try container.decodeIfPresent(String.self, forKey: .systemPrompt) ?? defaults.systemPrompt
        lastModelID = try container.decodeIfPresent(String.self, forKey: .lastModelID)
        engineID = try container.decodeIfPresent(String.self, forKey: .engineID)
        perModel = try container.decodeIfPresent([String: ModelSettings].self, forKey: .perModel) ?? [:]
        enabledSkills = try container.decodeIfPresent([String].self, forKey: .enabledSkills) ?? []
        alwaysAllowedTools = try container.decodeIfPresent([String].self, forKey: .alwaysAllowedTools) ?? []
        serverExposed = try container.decodeIfPresent(Bool.self, forKey: .serverExposed) ?? defaults.serverExposed
        serverPort = try container.decodeIfPresent(Int.self, forKey: .serverPort) ?? defaults.serverPort
        serverOnNetwork = try container.decodeIfPresent(Bool.self, forKey: .serverOnNetwork) ?? defaults.serverOnNetwork
        serverAPIKey = try container.decodeIfPresent(String.self, forKey: .serverAPIKey) ?? defaults.serverAPIKey
        threads = try container.decodeIfPresent(Int.self, forKey: .threads)
        //Older files saved the panel as open by default, so that was not a choice
        let named = try container.decodeIfPresent(Int.self, forKey: .layoutFormat) != nil
        showInspector = named ? try container.decodeIfPresent(Bool.self, forKey: .showInspector) ?? defaults.showInspector : defaults.showInspector
        showAdvanced = (try? container.decodeIfPresent(Bool.self, forKey: .showAdvanced)) ?? defaults.showAdvanced
        showFigures = try container.decodeIfPresent(Bool.self, forKey: .showFigures) ?? !named
        modelUse = (try? container.decodeIfPresent([String: ModelUse].self, forKey: .modelUse)) ?? [:]
        modelOrder = (try? container.decodeIfPresent(ModelOrder.self, forKey: .modelOrder)) ?? defaults.modelOrder
        checksForUpdates = (try? container.decodeIfPresent(Bool.self, forKey: .checksForUpdates)) ?? defaults.checksForUpdates
        skippedVersion = (try? container.decodeIfPresent(String.self, forKey: .skippedVersion)) ?? defaults.skippedVersion
        lastVersion = (try? container.decodeIfPresent(String.self, forKey: .lastVersion)) ?? "" //Missing means a version before 0.3.1 saved this
        settingsBeforeOpening = (try? container.decodeIfPresent(Bool.self, forKey: .settingsBeforeOpening)) ?? defaults.settingsBeforeOpening
    }

    static var loadProblem: String?

    //A file that cannot be read is moved aside, or the next change would save over it
    static func load(from file: URL = AppInfo.settingsFile) -> AppSettings
    {
        guard let data = try? Data(contentsOf: file) else { return AppSettings() }
        if let settings = try? JSONDecoder().decode(AppSettings.self, from: data) { return settings }
        let aside = file.deletingPathExtension().appendingPathExtension("broken.json")
        try? FileManager.default.removeItem(at: aside)
        if (try? FileManager.default.moveItem(at: file, to: aside)) != nil
        {
            loadProblem = "The settings file could not be read, so the defaults are in use. The unreadable file was kept as \(aside.lastPathComponent) in \(aside.deletingLastPathComponent().path)."
        }
        else
        {
            loadProblem = "The settings file could not be read, so the defaults are in use. Changing a setting will replace it."
        }
        return AppSettings()
    }

    func save(to file: URL = AppInfo.settingsFile)
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    static func composeSystemPrompt(userPrompt: String, skills: [Skill]) -> String?
    {
        let own = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let catalogue = SkillPrompt.catalogue(skills)
        if own.isEmpty && catalogue.isEmpty { return nil }
        if catalogue.isEmpty { return own }
        if own.isEmpty { return catalogue }
        return own + "\n\n" + catalogue
    }
}

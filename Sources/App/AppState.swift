import Foundation
import Combine

//What the app stores. What it does with it is in the AppState+ files, one per area

@MainActor
final class AppState: ObservableObject
{
    @Published var screen: Screen = .chat
    var ramBytes = ProcessInfo.processInfo.physicalMemory
    var freeMemory: () -> FreeMemory.Reading? = FreeMemory.read //Only changed by the self-tests
    var memorySpeed = MemorySpeed.here
    @Published var showChatList = WindowKeeper.shared.memory.showChatList
    {
        didSet { if showChatList != oldValue { WindowKeeper.shared.setChatList(showChatList) } }
    }
    @Published var searchingChats = false
    var listKeepsKeys = false
    var shownNames: (ids: [String], names: [String: String]) = ([], [:])
    @Published var wantsPresets = false
    @Published var narrowWindow = false
    @Published var narrowPanel: SidePanel?

    @Published var settings: AppSettings
    {
        didSet
        {
            if settings != oldValue { settings.save() }
            if settings.checksForUpdates != oldValue.checksForUpdates { watchForUpdates() }
            if settings.forceDark != oldValue.forceDark { AppLook.apply(alwaysDark: settings.forceDark) }
        }
    }
    @Published var settingsProblem: String? //Set when settings.json was unreadable and had to be put aside

    @Published var releases: [AppRelease] = []
    @Published var updateCheck = UpdateCheck.notYet
    @Published var shownNews: UpdateNews?
    @Published var updateAnswer: String? //What the menu item found when there is nothing newer
    @Published var fetchedVersion: AppVersion? //Its download was started
    var updateTask: Task<Void, Never>?
    @Published var updateStage: UpdateStage? //Nil until Update is pressed
    var updateJob: DownloadJob?
    var restartTask: Task<Void, Never>?

    @Published var engines: [Engine] = []
    @Published var engine: Engine?
    @Published var loadState: LoadState = .unloaded
    @Published var loadStarted: Date?
    let logLines = EngineLogLines()
    var engineLog: [String] { get { logLines.lines } set { logLines.lines = newValue } }
    @Published var engineMemoryBytes: UInt64 = 0
    @Published var engineMemory = EngineProcess.Memory()
    @Published var engineReport = EngineLogReport()
    @Published var engineCapabilities = EngineCapabilities.unknown
    @Published var otherEngineHelp: [String: EngineCapabilities] = [:] //By engine id. Missing means not asked yet
    @Published var lastFailure: LoadFailure?
    @Published var planNotice: String? //Why a model was opened another way than first tried
    var pastRuns = PastRuns.load() { didSet { if pastRuns != oldValue { pastRuns.save() } } }
    @Published var picker: PickerPage?
    var askedOver: LoadedModel? //Still loaded while a warning about another model is up
    var expectedSeconds: Int? //Set before loadStarted, which redraws
    var loadNumber = 0 //Goes up with each load, so a slow old one cannot finish over a newer one
    var process: EngineProcess?
    var recovery = EngineRecovery()
    var lastReply: (message: ChatMessage, engineFailed: Bool)?
    var closingProcess: EngineProcess? //May still be saving when the app quits
    var memoryTimer: Timer?
    var picturesRefused: [String: String] = [:] //Why the engine would not start with a model's picture file, by model
    var pictureCutShort = false
    var picturesLastSent: [String] = []
    var warmingUp = false
    var testExtra: [String: JSONValue] = [:] //Only set by the self-tests

    @Published var models: [LocalModel] = []
    @Published var selectedModelID: String? //Loaded, being loaded, or the one Load would open
    @Published var searchResults: [HFModel] = []
    @Published var searchError: String?
    @Published var isSearching = false
    var scanNumber = 0 //The same as loadNumber, for the models folder
    var searchNumber = 0
    @Published var repoFiles: [HFModelFile] = []
    @Published var repoFilesFor: String?
    @Published var repoError: String?
    @Published var downloads: [DownloadItem] = []
    {
        didSet { for item in downloads { item.onState = { [weak self] in self?.objectWillChange.send() } } }
    }
    @Published var incompleteModels: [LocalModel] = []
    @Published var repoInfo: HFRepoInfo?
    @Published var repoExtras: [HFModelFile] = []
    @Published var repoLoading = false
    @Published var modelNotice: String?
    @Published var importedModel: URL?
    @Published var isImporting = false
    let searchDebouncer = Debouncer()
    let library: ModelLibrary

    @Published var conversations: [Conversation] = []
    @Published var currentID: UUID?
    @Published var isGenerating = false { didSet { keepScreen() } }
    let screenKeeper = ScreenKeeper()
    let live = LiveReply()
    var generation: Task<Void, Never>?
    var generatingConversation: UUID? //The chat being replied to, which may not be the open one
    @Published var samplingDefaults: SamplingDefaults?
    @Published var editingSchema = false
    var schemasPutAway: [UUID: String] = [:]
    var checkedSchema: (format: ReplyFormat, check: SchemaCheck?)?
    @Published var attached: [PreparedPicture] = []
    {
        didSet { if waiting.isWaiting, attached != oldValue { settleWaiting(.edited) } }
    }
    @Published var attachedDocuments: [PreparedDocument] = []
    {
        didSet
        {
            if waiting.isWaiting, attachedDocuments != oldValue { settleWaiting(.edited) }
            if attachedDocuments.isEmpty { (documentAdvice, documentCounts) = (nil, [:]) }
        }
    }
    @Published var documentsReading: [DocumentReading] = []
    var documentTasks: [UUID: Task<(DocumentFile?, Result<DocumentText, Error>), Never>] = [:]
    @Published var documentQuestions: [DocumentQuestion] = []
    @Published var documentNotice: String?
    @Published var documentCounts: [UUID: DocumentCount] = [:]
    @Published var documentAdvice: DocumentAdvice?
    @Published var checkingDocuments = false
    @Published var choosingPages: UUID?
    @Published var viewedDocument: ViewedDocument?
    let draft = Draft()
    @Published var waiting = WaitingSend()
    @Published var preparingPictures = 0
    @Published var viewedPicture: ViewedPicture?
    @Published var pictureOffers: [String: PictureOffer] = [:]
    @Published var withPictureFile = true
    @Published var pictureNotice: String?
    @Published var editingMessageID: UUID?
    let conversationStore: ConversationStore

    @Published var mcpConfig = MCPConfig()
    @Published var mcpDraft = ConfigDraft() //Kept here so leaving the page does not lose unsaved text
    @Published var mcpStates: [MCPManager.ServerState] = []
    {
        didSet { if mcpStates != oldValue { toolStatesChanged() } }
    }
    @Published var pendingApproval: ToolApproval? { didSet { keepScreen() } }
    var allowedFile: AllowedFile?
    @Published var toolSettings = ToolSettings.load()
    {
        didSet { if toolSettings != oldValue { toolSettingsChanged() } }
    }
    @Published var toolNotice: String?
    var approvalContinuation: CheckedContinuation<ToolDecision, Never>?
    let mcp: MCPManager =
    {
        let manager = MCPManager()
        manager.resultLimitTokens = ToolSettings.load().resultLimitTokens
        return manager
    }()

    @Published var skills: [Skill] = []
    let skillStore: SkillStore

    @Published var presets: [Preset] = []
    @Published var presetProblems: [String] = []
    @Published var presetDialog: PresetDialog?
    @Published var presetNotice: String?
    var readMarks: [UUID: ReadMark] = [:] //The system prompt the engine last read each chat with
    let presetStore: PresetStore

    init()
    {
        AppInfo.createFolders()
        settings = AppSettings.load()
        conversationStore = ConversationStore()
        library = ModelLibrary()
        skillStore = SkillStore()
        presetStore = PresetStore()

        conversations = conversationStore.loadAll()
        currentID = conversations.first?.id
        refreshEngines()
        refreshModels()
        refreshSkills()
        refreshPresets()
        restoreDownloads()
        draft.changed = { [weak self] in self?.settleWaiting(.edited) }

        mcp.onChange =
        { [weak self] in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.mcpStates = self?.mcp.states ?? [] } }
        }
        mcpConfig = MCPConfig.load()
        let config = mcpConfig
        Task { await mcp.apply(config) }
        EngineProcess.stopLeftover()
    }

    func shutDown()
    {
        generation?.cancel()
        mcp.stopAll()
        //The engine still writes to its files as it closes, so the app waits for it
        process?.stopAndWait(timeout: 5)
        closingProcess?.waitUntilGone(timeout: 5)
        process = nil
    }
}

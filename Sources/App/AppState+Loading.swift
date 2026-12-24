import AppKit
import Combine

enum PickerPage: Equatable
{
    case menu
    case list
    case settings(modelID: String, fromList: Bool) //fromList: there is a list to go back to
}

//Kept apart from AppState, so typing only redraws the message box
@MainActor
final class Draft: ObservableObject
{
    @Published var text = "" { didSet { if text != oldValue { changed?() } } }
    var changed: (() -> Void)?
}

@MainActor
extension AppState
{
    var isLoading: Bool
    {
        if case .loading = loadState { return true }
        return false
    }

    func togglePicker()
    {
        if picker == nil { openPicker() } else { closePicker() }
    }

    func openPicker()
    {
        picker = .menu
        rescanModels() //A model may have been added by hand
    }

    func openAllModels()
    {
        openPicker()
        picker = .list
    }

    func closePicker()
    {
        if picker != nil { picker = nil }
    }

    func openLoadSettings(_ id: String? = nil)
    {
        guard let id = id ?? loadedModel?.modelID ?? selectedModelID else { return openPicker() }
        picker = .settings(modelID: id, fromList: false)
    }

    func pick(_ model: LocalModel, byHand: Bool = false)
    {
        guard model.canBeLoaded else { return }
        if byHand { picker = .settings(modelID: model.id, fromList: true) }
        else if loadedModel?.modelID == model.id, !needsReload { closePicker() }
        else if loadingModel?.id == model.id { closePicker() } //Already on its way, starting again would lose progress
        else { begin(model) }
    }

    //Every button that opens a model for the first time. Option turns the setting round
    func choose(_ model: LocalModel, option: Bool = NSEvent.modifierFlags.contains(.option), fromList: Bool = false)
    {
        guard model.canBeLoaded else { return }
        let shows = ModelPicking.opensSettings(settingsFirst: settings.settingsBeforeOpening, option: option)
        if shows, loadingModel?.id != model.id { picker = .settings(modelID: model.id, fromList: fromList) }
        else { pick(model) }
    }

    func chooseSelectedModel()
    {
        guard let model = modelToLoad else { return openPicker() }
        choose(model)
    }

    //Every load button and menu item comes through here
    func begin(_ model: LocalModel, force: Bool = false, thoughShort: Bool = false)
    {
        closePicker()
        Task { await load(model, force: force, thoughShort: thoughShort) }
    }

    //The last one asked for, or the last one used when the app opens
    var modelToLoad: LocalModel?
    {
        if let selectedModel, selectedModel.canBeLoaded { return selectedModel }
        return ModelPicking.starting(models, uses: settings.modelUse, lastID: settings.lastModelID)
    }

    func loadSelectedModel()
    {
        guard let model = modelToLoad else { return openPicker() }
        begin(model)
    }

    func confirmLoad()
    {
        guard case .needsConfirmation(let id, _, let short) = loadState, let model = models.first(where: { $0.id == id }) else { return }
        begin(model, force: short == nil, thoughShort: short != nil)
    }

    //A model that was already loaded stays loaded
    func declineLoad()
    {
        guard case .needsConfirmation = loadState else { return }
        settleWaiting(.stopped)
        if let before = askedOver, process?.isRunning == true
        {
            selectedModelID = before.modelID
            loadState = .loaded(before)
        }
        else { unload() }
        askedOver = nil
    }

    var loadingModel: LocalModel?
    {
        guard case .loading(let id, _) = loadState else { return nil }
        return models.first { $0.id == id }
    }

    func way(of estimate: LoadEstimate, engineID: String) -> String
    {
        estimate.layoutID.isEmpty ? engineID : "\(engineID) \(estimate.layoutID)"
    }

    //With no model ready the message waits in the box while one loads
    func submit()
    {
        let text = draft.text
        guard canSubmit else { return }
        switch loadState
        {
        case .loaded(let loaded):
            if !attachedDocuments.isEmpty
            {
                hold(text)
                settleWaiting(.loaded(seesPictures: loaded.seesPictures)) //Counts the documents first
            }
            else if send(text, pictures: attached) { emptyBox() }
        case .needsConfirmation:
            return
        case .loading:
            hold(text)
        case .unloaded, .failed:
            guard let model = modelToLoad else { return openPicker() } //No clear choice, so ask the user
            hold(text)
            begin(model)
        }
    }

    var canSubmit: Bool
    {
        guard !isGenerating, preparingPictures == 0, documentsReading.isEmpty, !waiting.isWaiting, schemaProblem == nil, engine != nil, !models.isEmpty else { return false }
        return !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attached.isEmpty || !attachedDocuments.isEmpty
    }

    func hold(_ text: String)
    {
        if current == nil { newConversation() }
        guard let chat = currentID else { return }
        _ = waiting.hold(WaitingMessage(text: text, pictures: attached, chat: chat, documents: attachedDocuments))
    }

    //True when it was sent or is about to be
    @discardableResult
    func settleWaiting(_ event: WaitingSend.Event) -> Bool
    {
        if case .loaded(let sees) = event, let held = waiting.message, !held.documents.isEmpty, sees || held.pictures.isEmpty
        {
            checkThenSend(held)
            return true
        }
        return deliver(event)
    }

    @discardableResult
    func deliver(_ event: WaitingSend.Event) -> Bool
    {
        guard waiting.isWaiting else { return false }
        var next = waiting
        let step = next.take(event)
        if next != waiting { waiting = next }
        guard case .send(let message) = step else { return false }
        //Pictures may fail to save, then the message stays in the box
        guard send(message.text, pictures: message.pictures, documents: message.documents, to: message.chat) else { return false }
        emptyBox()
        return true
    }

    private func emptyBox()
    {
        draft.text = ""
        attached = []
        pictureNotice = nil
        attachedDocuments = []
        documentNotice = nil
    }
}

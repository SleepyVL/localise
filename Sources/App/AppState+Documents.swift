import Foundation
import UniformTypeIdentifiers

struct DocumentReading: Identifiable, Equatable
{
    var id = UUID()
    var name: String
    var done = 0
    var total = 0
}

struct DocumentQuestion: Identifiable
{
    enum Kind: Equatable
    {
        case password(wrong: Bool)
        case scanned(pages: Int)
    }

    var id = UUID()
    var file: DocumentFile
    var kind: Kind
    var password: String? //Only kept while the question is open
}

struct DocumentCount: Equatable
{
    var tokens: Int
    var range: DocumentRange?
    var modelID: String
}

struct DocumentAdvice: Equatable
{
    var fit: DocumentFit
    var longer: Int? //A context that would fit it and this Mac can run
    var longest: Int?
    var reading: String? //nil when it is quick or the speed is not known
    var asked = false
}

struct ViewedDocument: Identifiable
{
    var id: UUID
    var facts: DocumentFacts
    var notes: [String]
    var text: @Sendable () -> DocumentText? //May read a file, so not for the main thread
}

@MainActor
extension AppState
{
    static let MAX_DOCUMENTS = 10 //In one message

    func add(_ sources: [PictureSource])
    {
        let documents = sources.filter { $0.isDocument }
        attach(sources.filter { !$0.isDocument })
        if !documents.isEmpty { read(documents.map { source in { try source.document() } }, names: documents.map(\.name)) }
    }

    //One at a time and off the main thread
    private func read(_ files: [@Sendable () throws -> DocumentFile], names: [String], password: String? = nil)
    {
        documentNotice = nil
        let room = max(AppState.MAX_DOCUMENTS - attachedDocuments.count - documentsReading.count, 0)
        if files.count > room { documentNotice = "A message can hold \(AppState.MAX_DOCUMENTS) documents." }
        let batch = zip(files, names).prefix(room).map { (entry: DocumentReading(name: $1), file: $0) }
        documentsReading += batch.map(\.entry)
        Task
        {
            for (entry, file) in batch where documentsReading.contains(where: { $0.id == entry.id })
            {
                let work = Task.detached(priority: .userInitiated)
                { [weak self] () -> (DocumentFile?, Result<DocumentText, Error>) in
                    var read: DocumentFile?
                    var told = Date.distantPast
                    let result = Result
                    {
                        let file = try file()
                        read = file
                        return try DocumentReader.read(file, password: password)
                        { done, total in
                            guard Date().timeIntervalSince(told) > 0.1 else { return }
                            told = Date()
                            DispatchQueue.main.async { MainActor.assumeIsolated { self?.tell(entry.id, done, total) } }
                        }
                    }
                    return (read, result)
                }
                documentTasks[entry.id] = work
                let (opened, result) = await work.value
                documentTasks[entry.id] = nil
                guard documentsReading.contains(where: { $0.id == entry.id }) else { continue } //Stopped meanwhile
                documentsReading.removeAll { $0.id == entry.id }
                take(result, name: entry.name, file: opened, password: password)
            }
        }
    }

    private func tell(_ id: UUID, _ done: Int, _ total: Int)
    {
        guard let index = documentsReading.firstIndex(where: { $0.id == id }) else { return }
        documentsReading[index].done = done
        documentsReading[index].total = total
    }

    private func take(_ result: Result<DocumentText, Error>, name: String, file: DocumentFile?, password: String?)
    {
        switch result
        {
        case .success(let text):
            if attachedDocuments.contains(where: { $0.name == name && $0.text.parts == text.parts })
            {
                documentNotice = "\(name) is in this message already."
                return
            }
            attachedDocuments.append(PreparedDocument(name: name, text: text))
            if !text.notes.isEmpty { documentNotice = "\(name): " + text.notes.joined(separator: " ") }
        case .failure(let problem as DocumentProblem):
            guard let file else { return documentNotice = problem.localizedDescription }
            switch problem
            {
            case .locked: documentQuestions.append(DocumentQuestion(file: file, kind: .password(wrong: false)))
            case .wrongPassword: documentQuestions.append(DocumentQuestion(file: file, kind: .password(wrong: true)))
            case .noText(_, let pages): documentQuestions.append(DocumentQuestion(file: file, kind: .scanned(pages: pages), password: password))
            default: documentNotice = problem.localizedDescription
            }
        case .failure(let error):
            if !(error is CancellationError) { documentNotice = error.localizedDescription }
        }
    }

    func stopReading(_ id: UUID)
    {
        documentsReading.removeAll { $0.id == id }
        documentTasks[id]?.cancel()
    }

    func open(_ question: DocumentQuestion, password: String)
    {
        documentQuestions.removeAll { $0.id == question.id }
        let file = question.file
        read([{ file }], names: [file.name], password: password)
    }

    func dismiss(_ question: DocumentQuestion)
    {
        documentQuestions.removeAll { $0.id == question.id }
    }

    func addPages(of question: DocumentQuestion, _ range: ClosedRange<Int>)
    {
        if let refusal = pictureRefusal { return pictureNotice = refusal }
        let room = max(AppState.MAX_ATTACHED - attached.count - preparingPictures, 0)
        guard room > 0 else { return pictureNotice = "A message can hold \(AppState.MAX_ATTACHED) pictures." }
        dismiss(question)
        let pages = range.lowerBound...min(range.upperBound, range.lowerBound + room - 1)
        preparingPictures += pages.count
        if pages.count < range.count { pictureNotice = "Only page\(pages.count == 1 ? " \(pages.lowerBound) was" : "s \(pages.lowerBound) to \(pages.upperBound) were") added: a message can hold \(AppState.MAX_ATTACHED) pictures." }
        Task
        {
            for number in pages
            {
                let result = await Task.detached(priority: .userInitiated)
                { () -> Result<PreparedPicture?, Error> in
                    Result
                    {
                        var made: PreparedPicture?
                        try DocumentReader.pictures(of: question.file, password: question.password, pages: number...number) { made = $0 }
                        return made
                    }
                }.value
                preparingPictures -= 1
                switch result
                {
                case .success(let picture): if let picture { attached.append(picture) }
                case .failure(let error): pictureNotice = error.localizedDescription
                }
            }
        }
    }

    //nil until it has been counted as it is now
    func tokens(of document: PreparedDocument) -> Int?
    {
        guard let count = documentCounts[document.id], count.range == document.range, count.modelID == loadedModel?.modelID else { return nil }
        return count.tokens
    }

    //The text being typed is left out, it is counted on Send
    var documentCountKey: String
    {
        guard !attachedDocuments.isEmpty, let loaded = loadedModel, !isGenerating else { return "" }
        let documents = attachedDocuments.map { "\($0.id) \($0.range?.first ?? 0) \($0.range?.last ?? 0)" }
        let chat = current.map { "\($0.id) \($0.messages.count) \(String(describing: $0.firstSentID)) \($0.thinkingOff == true)" } ?? ""
        return ([loaded.modelID, "\(loaded.contextLength) \(loaded.port)", chat, "\(attached.count) \(toolsSent.count) \(skillsSent.count) \(userSystemPrompt.hashValue)"] + documents).joined(separator: "|")
    }

    func countDocuments() async
    {
        guard !documentCountKey.isEmpty else { return }
        let key = documentCountKey
        let advice = await advice(text: draft.text, pictures: attached, documents: attachedDocuments, chat: current)
        if key == documentCountKey, !Task.isCancelled { documentAdvice = advice }
    }

    //nil when the engine cannot say
    private func advice(text: String, pictures: [PreparedPicture], documents: [PreparedDocument], chat: Conversation?) async -> DocumentAdvice?
    {
        guard let loaded = loadedModel, let process else { return nil }
        let (url, key) = (process.baseURL, engineAPIKey)
        for document in documents where tokens(of: document) == nil
        {
            let tokens = await Task.detached(priority: .userInitiated) { await TokenCounter.text(document.wrapped, baseURL: url, apiKey: key) }.value
            guard loadedModel?.modelID == loaded.modelID else { return nil }
            if let tokens { documentCounts[document.id] = DocumentCount(tokens: tokens, range: document.range, modelID: loaded.modelID) }
        }
        let store = conversationStore.documents
        let history = chat?.sentMessages ?? []
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let system = AppSettings.composeSystemPrompt(userPrompt: chat.map { userSystemPrompt(for: $0) } ?? userSystemPrompt, skills: skillsSent(in: chat))
        let (tools, limit, extra) = (toolsSent(in: chat), toolResultLimit, requestExtra(for: chat))
        let counted = await Task.detached(priority: .userInitiated)
        { () -> Int? in
            let message = ChatMessage(role: .user, content: DocumentWords.joined(documents.map(\.wrapped), typed))
            let filled = store.fill(history, in: chat?.id ?? UUID()) + [message]
            let body = ChatRequest.body(systemPrompt: system, history: filled, tools: tools, sampling: SamplingSettings(), toolResultLimit: limit, extra: extra)
            return await TokenCounter.request(body, baseURL: url, apiKey: key)
        }.value
        guard let counted, loadedModel?.modelID == loaded.modelID else { return nil }

        //The engine only reads pictures once sent, so this is an estimate
        var seen = 0
        if loaded.seesPictures
        {
            for picture in history.flatMap({ $0.pictures ?? [] }) { seen += picture.roughTokens }
            for picture in pictures
            {
                let most = picture.fullDetail ? PictureTuning.FULL_TOKENS : PictureTuning.NORMAL_TOKENS
                seen += min(picture.width * picture.height / 1024, most) + 2
            }
        }
        let thinks = chat?.thinkingOff != true && (canSwitchThinking || canLimitThinking)
        let fit = DocumentFit(needed: counted + seen, documents: documents.reduce(0) { $0 + (tokens(of: $1) ?? 0) }, context: loaded.contextLength,
                              room: DocumentFit.room(context: loaded.contextLength, thinks: thinks))
        var advice = DocumentAdvice(fit: fit)
        if !fit.fits
        {
            advice.longer = longerContext(for: fit.needed, thinks: thinks)
            if advice.longer == nil { advice.longest = longestContext }
        }
        let known = chat?.countStale == true ? 0 : chat?.contextTokens ?? 0
        let new = max(fit.needed - known, fit.documents)
        if let pace = readingPace, pace.seconds(for: new, after: fit.needed - new) >= 10 { advice.reading = pace.words(for: new, after: fit.needed - new) }
        return advice
    }

    private var readingPace: ReadingPace?
    {
        guard let name = loadedModel?.displayName else { return nil }
        let replies = conversations.flatMap(\.messages).filter { $0.modelName == name && $0.stats != nil }.sorted { $0.date < $1.date }
        return ReadingPace(replies.compactMap(\.stats))
    }

    private func contextFits() -> (limit: Int, fits: (Int) -> Bool)?
    {
        guard let loaded = loadedModel, let info = models.first(where: { $0.id == loaded.modelID })?.info, info.contextLength > 0 else { return nil }
        let (budget, preferred) = (budget, settings.preferredContext)
        var choices = loadChoices(for: loaded.modelID, info: info)
        return (info.contextLength, { length in
            choices.contextLength = length
            return FitCalculator.plan(info: info, budget: budget, preferredContext: preferred, choices: choices).verdict != .tooBig
        })
    }

    func longerContext(for needed: Int, thinks: Bool? = nil) -> Int?
    {
        guard let loaded = loadedModel, let (limit, fits) = contextFits() else { return nil }
        let thinks = thinks ?? (current?.thinkingOff != true && (canSwitchThinking || canLimitThinking))
        return DocumentFit.longer(than: loaded.contextLength, needed: needed, limit: limit, thinks: thinks, fits: fits)
    }

    private var longestContext: Int?
    {
        contextFits().flatMap { DocumentFit.longest(limit: $0.limit, fits: $0.fits) }
    }

    func loadLonger(_ length: Int, thenSend: Bool = false)
    {
        guard !isGenerating, let model = models.first(where: { $0.id == loadedModel?.modelID }) else { return }
        updateModelSettings(model.id) { $0.contextLength = length }
        if thenSend, canSubmit { hold(draft.text) }
        documentAdvice = nil
        begin(model)
    }

    func fittingRange(of document: PreparedDocument) -> DocumentRange?
    {
        guard let advice = documentAdvice, !advice.fit.fits, let tokens = tokens(of: document) else { return nil }
        let others = attachedDocuments.reduce(0) { $0 + ($1.id == document.id ? 0 : self.tokens(of: $1) ?? 0) }
        return DocumentFit.fitting(document.text, range: document.range, tokens: tokens, into: max(advice.fit.spare - others, 0))
    }

    func setRange(_ range: DocumentRange?, of id: UUID)
    {
        guard let index = attachedDocuments.firstIndex(where: { $0.id == id }) else { return }
        attachedDocuments[index].range = range?.within(attachedDocuments[index].text.count)
    }

    //The message waits in the box until the engine says it fits. Any change to the box cancels it
    func checkThenSend(_ held: WaitingMessage)
    {
        guard let loaded = loadedModel else { return }
        checkingDocuments = true
        Task
        {
            let found = await advice(text: held.text, pictures: held.pictures, documents: held.documents, chat: conversations.first { $0.id == held.chat })
            checkingDocuments = false
            guard waiting.message == held, loadedModel?.port == loaded.port, loadedModel?.modelID == loaded.modelID else { return }
            if var found, !found.fit.fits
            {
                found.asked = true
                documentAdvice = found
                settleWaiting(.stopped)
            }
            //Safe without a count, the engine refuses what is too long and cuts nothing
            else { deliver(.loaded(seesPictures: loaded.seesPictures)) }
        }
    }

    func view(_ document: PreparedDocument)
    {
        let text = document.text
        viewedDocument = ViewedDocument(id: document.id, facts: document.facts, notes: text.notes) { text }
    }

    func view(_ document: ChatDocument)
    {
        guard let chat = currentID else { return }
        let store = conversationStore.documents
        viewedDocument = ViewedDocument(id: document.id, facts: document.facts, notes: document.notes ?? []) { store.text(of: document, in: chat) }
    }
}

extension PictureSource
{
    var name: String
    {
        switch self
        {
        case .file(let url): return url.lastPathComponent
        case .data(_, let name): return name
        }
    }

    //SVG is text, so models read it as a document
    var isDocument: Bool
    {
        switch self
        {
        case .file(let url):
            guard let type = UTType(filenameExtension: url.pathExtension) else { return true }
            return !type.conforms(to: .image) || type.conforms(to: .svg)
        case .data(let data, _): return data.starts(with: Data("%PDF-".utf8))
        }
    }

    func document() throws -> DocumentFile
    {
        switch self
        {
        case .file(let url): return try DocumentFile(contentsOf: url)
        case .data(let data, let name): return DocumentFile(name: name, data: data)
        }
    }
}

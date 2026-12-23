import SwiftUI
import AppKit

struct DocumentChip: View
{
    var facts: DocumentFacts
    var tokens: Int?
    var warned = false //There was a problem reading it
    var suggestion: DocumentRange? = nil //The part that would fit
    @Binding var choosing: Bool
    var view: () -> Void
    var setRange: (DocumentRange?) -> Void
    var remove: () -> Void

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        HStack(spacing: Theme.SPACE.m)
        {
            DocumentLabel(facts: facts, tokens: tokens, warned: warned, view: view)
            if facts.count > 1
            {
                Button(facts.paged ? "Pages" : "Lines") { choosing = true }
                    .buttonStyle(BareButtonStyle(colour: facts.range == nil ? Theme.secondary : Theme.accent))
                    .font(Theme.caption)
                    .help("Choose which \(facts.unit)s the model is given")
                    .popover(isPresented: $choosing, arrowEdge: .top)
                    {
                        RangeEditor(facts: facts, suggestion: suggestion)
                        { range in
                            setRange(range)
                            choosing = false
                        }
                    }
            }
            IconButton(symbol: "xmark", help: "Take \(facts.name) out", action: remove)
        }
        .padding(.leading, Theme.SPACE.m)
        .padding(.trailing, Theme.SPACE.xxs)
        .frame(height: PictureChip.HEIGHT)
        .background(Theme.window, in: shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        .fixedSize()
    }
}

struct DocumentLabel: View
{
    var facts: DocumentFacts
    var tokens: Int?
    var warned = false
    var gone = false //Its text is no longer on this Mac
    var view: () -> Void

    var body: some View
    {
        Button(action: view)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                Image(systemName: gone ? "exclamationmark.triangle" : facts.paged ? "doc.richtext" : "doc.text")
                    .font(.system(size: Theme.ICON.bar)).foregroundStyle(warned || gone ? Theme.warn : Theme.secondary)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
                {
                    Text(facts.name).font(Theme.captionStrong).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200, alignment: .leading)
                    Text(gone ? "No longer on this Mac" : size).font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(gone)
        .help(gone ? "The model is told that there was a document here" : "\(facts.name). Click to see the text that the model is given.")
        .accessibilityLabel("Document: \(facts.name), \(size)")
    }

    //"12 pages, 8,412 tokens", or words until an engine has counted
    private var size: String
    {
        facts.extent + ", " + (tokens.map { "\(Figures.count($0)) token\($0 == 1 ? "" : "s")" } ?? "\(Figures.count(facts.words)) word\(facts.words == 1 ? "" : "s")\(facts.range == nil ? "" : " in all")")
    }
}

struct RangeEditor: View
{
    var facts: DocumentFacts
    var suggestion: DocumentRange?
    var most: Int? = nil //Most that can be sent at once, and never "all"
    var word = "Use"
    var done: (DocumentRange?) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    private var parsed: DocumentRange? { DocumentRange.parse(text, count: facts.count) }
    private var tooMany: Bool { parsed.map { range in most.map { range.last - range.first + 1 > $0 } ?? false } ?? false }

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            Text(facts.paged ? "Pages" : "Lines").font(Theme.heading).foregroundStyle(Theme.text)
            HStack(spacing: Theme.SPACE.m)
            {
                TextField("", text: $text, prompt: Text("1 to \(facts.count)").foregroundStyle(Theme.tertiary))
                    .textFieldStyle(.plain)
                    .font(Theme.label)
                    .focused($focused)
                    .onSubmit(use)
                    .accessibilityLabel(facts.paged ? "Pages" : "Lines")
                    .fieldBox(focused: focused, invalid: !text.isEmpty && (parsed == nil || tooMany), height: Theme.CONTROL)
                Button(word, action: use).buttonStyle(PrimaryButtonStyle()).disabled(parsed == nil || tooMany)
            }
            Text(most.map { "At most \($0) at a time, such as 5 to \(4 + $0)." } ?? "One \(facts.unit), or a run of them such as 5 to 12. Only those are given to the model.")
                .font(Theme.caption).foregroundStyle(Theme.tertiary).fixedSize(horizontal: false, vertical: true)
            if let suggestion
            {
                Button("\(suggestion.first) to \(Figures.count(suggestion.last)) would fit") { done(suggestion) }.buttonStyle(StandardButtonStyle(small: true))
            }
            if most == nil, facts.range != nil { Button("Use all of it") { done(nil) }.buttonStyle(StandardButtonStyle(small: true)) }
        }
        .padding(Theme.SPACE.l)
        .frame(width: 260, alignment: .leading)
        .background(Theme.sidebar)
        .onAppear
        {
            text = facts.range.map { $0.first == $0.last ? "\($0.first)" : "\($0.first) to \($0.last)" } ?? ""
            focused = true
        }
    }

    private func use()
    {
        if let parsed, !tooMany { done(parsed) }
    }
}

struct DocumentNotices: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        if let question = state.documentQuestions.first
        {
            switch question.kind
            {
            case .password(let wrong): PasswordStrip(question: question, wrong: wrong).id(question.id)
            case .scanned(let pages): ScannedStrip(question: question, pages: pages).id(question.id)
            }
        }
        if let notice = state.documentNotice
        {
            NoticeStrip(text: notice, colour: Theme.warn, symbol: "doc", block: true)
            {
                Button("Dismiss") { state.documentNotice = nil }.buttonStyle(StandardButtonStyle(small: true))
            }
        }
        if let advice = state.documentAdvice, !advice.fit.fits, !state.waiting.isWaiting, let name = state.loadedModel.map({ state.name(of: $0) })
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.m)
            {
                NoticeStrip(text: words(advice, name), colour: Theme.warn, symbol: "exclamationmark.triangle.fill", block: true)
                HStack(spacing: Theme.SPACE.m)
                {
                    if let longer = advice.longer
                    {
                        Button("Reopen with \(Figures.count(longer))\(advice.asked ? " and send" : "")") { state.loadLonger(longer, thenSend: advice.asked) }
                            .buttonStyle(PrimaryButtonStyle(small: true))
                            .help("Opens \(name) again with a context of \(Figures.count(longer)) tokens, which it then keeps. It needs more memory, and may be slower.")
                    }
                    if let largest = state.attachedDocuments.filter({ $0.text.count > 1 }).max(by: { (state.tokens(of: $0) ?? 0) < (state.tokens(of: $1) ?? 0) })
                    {
                        Button("Choose \(largest.facts.unit)s") { state.choosingPages = largest.id }.buttonStyle(StandardButtonStyle(small: true))
                            .help("Send only a part of \(largest.name)")
                    }
                    if state.canLeaveOutOldest, advice.fit.documents + advice.fit.room < advice.fit.context
                    {
                        Button("Leave out the oldest messages") { state.leaveOutOldest() }.buttonStyle(StandardButtonStyle(small: true))
                            .help("The oldest messages stay on screen but are no longer sent")
                    }
                }
            }
        }
    }

    private func words(_ advice: DocumentAdvice, _ name: String) -> String
    {
        let fit = advice.fit
        let chat = state.current?.messages.isEmpty == false ? " with the chat so far" : ""
        var text = "This message comes to \(Figures.count(fit.needed)) tokens\(chat), and \(name) holds \(Figures.count(fit.context)), of which \(Figures.count(fit.room)) are kept for the reply. Nothing has been cut."
        if advice.longer == nil
        {
            if let longest = advice.longest, longest > fit.context { text += " Even its longest context on this Mac, \(Figures.count(longest)), is too short." }
            else { text += " This is the longest context it can have on this Mac." }
        }
        else if let reading = advice.reading { text += " Reading all of it would take \(reading) the first time." }
        return text
    }
}

//The password is used once and never saved
private struct PasswordStrip: View
{
    @EnvironmentObject var state: AppState
    var question: DocumentQuestion
    var wrong: Bool
    @State private var password = ""
    @FocusState private var focused: Bool

    var body: some View
    {
        NoticeStrip(text: wrong ? "That is not the password for \(question.file.name)." : "\(question.file.name) needs a password.",
                    colour: wrong ? Theme.bad : Theme.warn, symbol: "lock.fill", block: true)
        {
            SecureField("", text: $password, prompt: Text("Password").foregroundStyle(Theme.tertiary))
                .textFieldStyle(.plain)
                .font(Theme.label)
                .focused($focused)
                .onSubmit(open)
                .accessibilityLabel("Password for \(question.file.name)")
                .fieldBox(focused: focused, invalid: wrong && password.isEmpty, height: Theme.CONTROL_SMALL)
                .frame(width: 150)
            Button("Open", action: open).buttonStyle(PrimaryButtonStyle(small: true)).disabled(password.isEmpty)
            Button("Dismiss") { state.dismiss(question) }.buttonStyle(StandardButtonStyle(small: true))
        }
        .onAppear { focused = true }
    }

    private func open()
    {
        if !password.isEmpty { state.open(question, password: password) }
    }
}

//A PDF with no text, so only a model that reads pictures can use it
private struct ScannedStrip: View
{
    @EnvironmentObject var state: AppState
    var question: DocumentQuestion
    var pages: Int
    @State private var choosing = false

    var body: some View
    {
        let refusal = state.pictureRefusal
        let most = AppState.MAX_ATTACHED
        let words = DocumentProblem.noText(question.file.name, pages: pages).localizedDescription
        NoticeStrip(text: words + " " + (refusal.map { "A model that sees could be shown them. " + $0 }
                                             ?? "The model can look at \(pages == 1 ? "it as a picture" : pages > most ? "\(most) of them at a time as pictures" : "them as pictures") instead."),
                    colour: Theme.warn, symbol: "doc.viewfinder", block: true)
        {
            if refusal == nil
            {
                Button(pages == 1 ? "Add the page" : pages > most ? "Add the first \(most)" : "Add all \(pages)") { state.addPages(of: question, 1...min(pages, most)) }
                    .buttonStyle(PrimaryButtonStyle(small: true))
                if pages > 1
                {
                    Button("Choose pages") { choosing = true }.buttonStyle(StandardButtonStyle(small: true))
                        .popover(isPresented: $choosing, arrowEdge: .top)
                        {
                            RangeEditor(facts: DocumentFacts(name: question.file.name, paged: true, count: pages, words: 0), most: most, word: "Add")
                            { range in
                                choosing = false
                                if let range { state.addPages(of: question, range.first...range.last) }
                            }
                        }
                }
            }
            Button("Dismiss") { state.dismiss(question) }.buttonStyle(StandardButtonStyle(small: true))
        }
    }
}

struct AttachedDocuments: View
{
    @EnvironmentObject var state: AppState

    var body: some View
    {
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            ScrollView(.horizontal)
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    ForEach(state.attachedDocuments)
                    { document in
                        DocumentChip(facts: document.facts, tokens: state.tokens(of: document), warned: !document.text.notes.isEmpty,
                                     suggestion: state.choosingPages == document.id ? state.fittingRange(of: document) : nil,
                                     choosing: Binding(get: { state.choosingPages == document.id }, set: { open in state.choosingPages = open ? document.id : nil }),
                                     view: { state.view(document) },
                                     setRange: { state.setRange($0, of: document.id) },
                                     remove: { state.attachedDocuments.removeAll { $0.id == document.id } })
                    }
                    ForEach(state.documentsReading) { ReadingDocument(reading: $0) }
                }
            }
            .scrollIndicators(.never)
            .frame(height: PictureChip.HEIGHT)
            if let line { Text(line).font(Theme.caption).foregroundStyle(Theme.tertiary) }
        }
        .task(id: state.documentCountKey) { await state.countDocuments() }
    }

    private var line: String?
    {
        guard let advice = state.documentAdvice, advice.fit.fits else { return nil }
        let size = "\(Figures.count(advice.fit.needed)) of \(Figures.count(advice.fit.context)) tokens\(state.current?.messages.isEmpty == false ? " with the chat so far" : "")"
        return size + (advice.reading.map { ". The first read takes \($0)." } ?? "")
    }
}

private struct ReadingDocument: View
{
    @EnvironmentObject var state: AppState
    var reading: DocumentReading

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        HStack(spacing: Theme.SPACE.m)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xs)
            {
                Text(reading.name).font(Theme.captionStrong).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200, alignment: .leading)
                if reading.total > 0
                {
                    Text("Reading page \(Figures.count(reading.done)) of \(Figures.count(reading.total))").font(Theme.caption).monospacedDigit().foregroundStyle(Theme.tertiary)
                }
                else { Text("Reading").font(Theme.caption).foregroundStyle(Theme.tertiary) }
            }
            ProgressView().controlSize(.small)
            IconButton(symbol: "xmark", help: "Stop reading \(reading.name)") { state.stopReading(reading.id) }
        }
        .padding(.leading, Theme.SPACE.m)
        .padding(.trailing, Theme.SPACE.xxs)
        .frame(height: PictureChip.HEIGHT)
        .background(Theme.window, in: shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
        .fixedSize()
    }
}

struct MessageDocuments: View
{
    @EnvironmentObject var state: AppState
    var message: ChatMessage

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.SPACE.s)
        {
            ForEach(message.documents ?? [])
            { document in
                let url = state.currentID.flatMap { state.conversationStore.documents.url(of: document, in: $0) }
                DocumentLabel(facts: document.facts, tokens: document.tokens, warned: document.notes != nil,
                              gone: !(url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false)) { state.view(document) }
                    .padding(.horizontal, Theme.CONTROL_INSET)
                    .frame(height: PictureChip.HEIGHT)
                    .background(Theme.raised, in: shape)
                    .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
                    .fixedSize()
            }
        }
    }
}

struct EditedDocuments: View
{
    @EnvironmentObject var state: AppState
    @Binding var documents: [ChatDocument]
    @State private var choosing: UUID?

    var body: some View
    {
        ScrollView(.horizontal)
        {
            HStack(spacing: Theme.SPACE.m)
            {
                ForEach(documents)
                { document in
                    DocumentChip(facts: document.facts, tokens: document.tokens, warned: document.notes != nil,
                                 choosing: Binding(get: { choosing == document.id }, set: { choosing = $0 ? document.id : nil }),
                                 view: { state.view(document) },
                                 setRange: { change(document.id, $0) },
                                 remove: { documents.removeAll { $0.id == document.id } })
                }
            }
        }
        .scrollIndicators(.never)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func change(_ id: UUID, _ range: DocumentRange?)
    {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        let range = range?.within(documents[index].facts.count)
        if documents[index].range != range { documents[index].tokens = nil } //The count was for the old range
        documents[index].range = range
    }
}

struct DocumentViewer: View
{
    struct Block: Identifiable
    {
        var id: Int
        var title: String? //"Page 3"
        var text: String
    }

    @EnvironmentObject var state: AppState
    var document: ViewedDocument
    @State private var blocks: [Block]?

    var body: some View
    {
        let window = NSApp.mainWindow?.contentLayoutRect.size ?? CGSize(width: 1100, height: 720)
        VStack(spacing: 0)
        {
            if !document.notes.isEmpty
            {
                NoticeStrip(text: document.notes.joined(separator: " "), colour: Theme.warn, symbol: "doc", block: true).padding(Theme.SPACE.l)
            }
            if let blocks
            {
                ScrollView
                {
                    LazyVStack(alignment: .leading, spacing: 0)
                    {
                        ForEach(blocks)
                        { block in
                            if let title = block.title
                            {
                                Text(title).font(Theme.captionStrong).foregroundStyle(Theme.tertiary).padding(.top, block.id == 0 ? 0 : Theme.SPACE.xl).padding(.bottom, Theme.SPACE.s)
                            }
                            if !block.text.isEmpty
                            {
                                Text(block.text).font(document.facts.paged ? Theme.body : Theme.code).lineSpacing(3).foregroundStyle(Theme.text).textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(Theme.SPACE.xl)
                }
                .frame(maxHeight: .infinity)
            }
            else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
            Hairline()
            HStack(spacing: Theme.SPACE.m)
            {
                Text(document.facts.name).font(Theme.labelStrong).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.middle)
                Text("\(document.facts.extent), as the model is given it").font(Theme.caption).foregroundStyle(Theme.tertiary).lineLimit(1)
                Spacer(minLength: Theme.SPACE.m)
                Button("Copy") { copy() }.buttonStyle(StandardButtonStyle())
                Button("Close") { state.viewedDocument = nil }.buttonStyle(StandardButtonStyle()).keyboardShortcut(.cancelAction)
            }
            .padding(Theme.SPACE.l)
        }
        .frame(width: min(max(window.width - 120, 480), 760), height: max(window.height - 100, 320))
        .background(Theme.sidebar)
        .task(id: document.id)
        {
            let (read, range, paged) = (document.text, document.facts.range, document.facts.paged)
            blocks = await Task.detached(priority: .userInitiated) { DocumentViewer.blocks(read(), range: range, paged: paged) }.value
        }
    }

    private func copy()
    {
        let (read, range) = (document.text, document.facts.range)
        Task
        {
            let text = await Task.detached { read()?.chosen(range).map(\.text).joined(separator: "\n\n") }.value
            if let text { Clipboard.copy(text) }
        }
    }

    //Drawn in pieces, because one text view with millions of letters freezes the window
    nonisolated static func blocks(_ text: DocumentText?, range: DocumentRange?, paged: Bool) -> [Block]
    {
        guard let text else { return [Block(id: 0, title: nil, text: "This document is no longer on this Mac.")] }
        var made: [Block] = []
        for part in text.chosen(range)
        {
            var title = paged ? "Page \(part.number)" + (part.text.isEmpty ? ", no text on it" : "") : nil
            for piece in pieces(DocumentWords.harmless(part.text))
            {
                made.append(Block(id: made.count, title: title, text: piece))
                title = nil
            }
        }
        return made
    }

    //About 40 lines at a time, with a limit for text that has no line ends
    nonisolated static func pieces(_ text: String) -> [String]
    {
        var made: [String] = []
        var (start, lines, letters) = (text.startIndex, 0, 0)
        for index in text.indices
        {
            letters += 1
            let ends = text[index] == "\n"
            if ends { lines += 1 }
            guard (ends && lines >= 40) || letters >= 4000 else { continue }
            let next = text.index(after: index)
            made.append(String(text[start..<(ends ? index : next)]))
            (start, lines, letters) = (next, 0, 0)
        }
        if start < text.endIndex || made.isEmpty { made.append(String(text[start...])) }
        return made
    }
}

import Foundation

struct DocumentText: Equatable
{
    var parts: [String]
    var paged = false
    var notes: [String] = []
    private(set) var count: Int
    private(set) var words: Int

    init(parts: [String], paged: Bool = false, notes: [String] = [])
    {
        self.parts = parts
        self.paged = paged
        self.notes = notes
        count = paged ? parts.count : parts.reduce(0) { $0 + DocumentText.lineCount($1) }
        words = parts.reduce(0) { $0 + DocumentText.wordCount($1) }
    }

    //Form feed, never found inside a page
    static let PAGE_BREAK = "\u{0C}"
    var file: String { parts.joined(separator: DocumentText.PAGE_BREAK) }

    init(file: String, paged: Bool)
    {
        self.init(parts: paged ? file.components(separatedBy: DocumentText.PAGE_BREAK) : [file], paged: paged)
    }

    //nil is all of it
    func chosen(_ range: DocumentRange?) -> [(number: Int, text: String)]
    {
        guard let range = range?.within(count) else { return parts.enumerated().map { ($0 + 1, $1) } }
        if paged { return (range.first...range.last).map { ($0, parts[$0 - 1]) } }
        let lines = parts.joined(separator: "\n").split(separator: "\n", maxSplits: range.last, omittingEmptySubsequences: false)
        return [(range.first, lines[(range.first - 1)..<range.last].joined(separator: "\n"))]
    }

    //Counts bytes, as a document can have millions of characters
    private static func lineCount(_ text: String) -> Int
    {
        text.isEmpty ? 0 : text.utf8.reduce(0) { $0 + ($1 == 10 ? 1 : 0) } + (text.utf8.last == 10 ? 0 : 1)
    }

    private static func wordCount(_ text: String) -> Int
    {
        var (count, inside) = (0, false)
        for byte in text.utf8
        {
            let space = byte <= 32
            if !space, !inside { count += 1 }
            inside = !space
        }
        return count
    }
}

//Counts from 1, both ends included
struct DocumentRange: Codable, Equatable
{
    var first: Int
    var last: Int

    func within(_ count: Int) -> DocumentRange?
    {
        let (low, high) = (max(min(first, last), 1), min(max(first, last), count))
        return low > high || (low == 1 && high == count) ? nil : DocumentRange(first: low, last: high)
    }

    //Takes "12", "5-12" or "5 to 12"
    static func parse(_ typed: String, count: Int) -> DocumentRange?
    {
        let text = typed.lowercased().replacingOccurrences(of: "to", with: "-").replacingOccurrences(of: "\u{2013}", with: "-").filter { !$0.isWhitespace && $0 != "," }
        let ends = text.split(separator: "-", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...2).contains(ends.count), let first = ends[0], let last = ends.last ?? nil, first >= 1, first <= last, first <= count else { return nil }
        return DocumentRange(first: first, last: min(last, count))
    }
}

struct PreparedDocument: Equatable, Identifiable
{
    var id = UUID()
    var name: String
    var text: DocumentText
    var range: DocumentRange?

    var facts: DocumentFacts { DocumentFacts(name: name, paged: text.paged, count: text.count, words: text.words, range: range?.within(text.count)) }
    var wrapped: String { DocumentWords.wrapped(name: name, text: text, range: range) }
}

struct ChatDocument: Codable, Equatable, Identifiable
{
    var id = UUID()
    var file: String
    var name: String
    var pages: Int?
    var lines: Int?
    var words: Int
    var range: DocumentRange?
    var tokens: Int?
    var notes: [String]?

    var facts: DocumentFacts { DocumentFacts(name: name, paged: pages != nil, count: pages ?? lines ?? 0, words: words, range: range) }

    //Used until the engine has counted
    var roughTokens: Int { tokens ?? max(words, 0) * 3 / 2 + 60 }
}

struct DocumentFacts: Equatable
{
    var name: String
    var paged: Bool
    var count: Int
    var words: Int
    var range: DocumentRange?

    var unit: String { paged ? "page" : "line" }

    var extent: String
    {
        guard let range else { return "\(DocumentFacts.figure(count)) \(unit)\(count == 1 ? "" : "s")" }
        if range.first == range.last { return "\(unit) \(DocumentFacts.figure(range.first)) of \(DocumentFacts.figure(count))" }
        return "\(unit)s \(DocumentFacts.figure(range.first)) to \(DocumentFacts.figure(range.last)) of \(DocumentFacts.figure(count))"
    }

    static func figure(_ value: Int) -> String { value.formatted(.number.locale(Locale(identifier: "en_GB"))) }
}

//Older versions of a message may still use a document, so it stays as long as its chat
struct DocumentStore
{
    var folder: URL

    func folder(of conversation: UUID) -> URL
    {
        folder.appendingPathComponent("\(conversation.uuidString).documents", isDirectory: true)
    }

    //nil when the name in the chat file is not a plain file name
    func url(of document: ChatDocument, in conversation: UUID) -> URL?
    {
        guard !document.file.hasPrefix("."), !document.file.contains("/"), (document.file as NSString).pathExtension == "txt" else { return nil }
        return folder(of: conversation).appendingPathComponent(document.file)
    }

    func save(_ document: PreparedDocument, tokens: Int? = nil, in conversation: UUID) throws -> ChatDocument
    {
        try FileManager.default.createDirectory(at: folder(of: conversation), withIntermediateDirectories: true)
        let text = document.text
        let saved = ChatDocument(id: document.id, file: "\(document.id.uuidString).txt", name: document.name, pages: text.paged ? text.count : nil,
                                 lines: text.paged ? nil : text.count, words: text.words, range: document.range?.within(text.count), tokens: tokens,
                                 notes: text.notes.isEmpty ? nil : text.notes)
        try Data(text.file.utf8).write(to: folder(of: conversation).appendingPathComponent(saved.file), options: .atomic)
        return saved
    }

    func text(of document: ChatDocument, in conversation: UUID) -> DocumentText?
    {
        guard let url = url(of: document, in: conversation), let data = try? Data(contentsOf: url) else { return nil }
        return DocumentText(file: String(decoding: data, as: UTF8.self), paged: document.pages != nil)
    }

    func removeAll(of conversation: UUID)
    {
        try? FileManager.default.removeItem(at: folder(of: conversation))
    }

    //Must build the same text every time so the engine can reuse it
    //Reads files, so not for the main thread
    func filled(_ history: [ChatMessage], in conversation: UUID) async -> [ChatMessage]
    {
        fill(history, in: conversation)
    }

    func fill(_ history: [ChatMessage], in conversation: UUID) -> [ChatMessage]
    {
        if !history.contains(where: { $0.documents != nil }) { return history }
        return history.map
        { message in
            guard let documents = message.documents, message.role == .user else { return message }
            var message = message
            let blocks = documents.map
            { document in
                text(of: document, in: conversation).map { DocumentWords.wrapped(name: document.name, text: $0, range: document.range) } ?? DocumentWords.missing(document.name)
            }
            message.content = DocumentWords.joined(blocks, message.content)
            message.documents = nil
            return message
        }
    }
}

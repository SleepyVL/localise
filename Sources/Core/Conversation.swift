import Foundation

enum ChatRole: String, Codable, Equatable
{
    case system
    case user
    case assistant
    case tool
}

struct ToolCall: Codable, Equatable, Identifiable
{
    var id: String
    var name: String
    var arguments: String //JSON text, exactly as the model wrote it
}

struct MessageStats: Codable, Equatable
{
    var tokensPerSecond: Double = 0
    var timeToFirstTokenMS: Double = 0
    var predictedTokens = 0
    var promptTokens = 0
    var cachedTokens: Int? //nil in chats saved before this was recorded
    var stopReason = ""
    var draftTokens: Int?
    var draftAccepted: Int?

    var draftsKeptPercent: Int?
    {
        guard let draftTokens, draftTokens > 0 else { return nil }
        let kept = min(max(draftAccepted ?? 0, 0), draftTokens)
        return Int((Double(kept) / Double(draftTokens) * 100).rounded())
    }

    //nil when the engine gave no count, never a guess
    var contextTokens: Int?
    {
        guard let cachedTokens else { return nil }
        let total = cachedTokens + promptTokens + predictedTokens
        return total > 0 ? total : nil
    }
}

struct ContextOverflow: Codable, Equatable
{
    var promptTokens: Int
    var contextLength: Int
}

//Regenerating or editing keeps the old version here
struct MessageVersion: Codable, Equatable
{
    var content: String
    var tail: [ChatMessage] = []
    var pictures: [ChatPicture]?
    var documents: [ChatDocument]?
}

struct ChatMessage: Codable, Equatable, Identifiable
{
    var id = UUID()
    var role: ChatRole
    var content = ""
    var reasoning: String?
    var thoughtSeconds: Int?
    var toolCalls: [ToolCall]?
    var toolCallID: String? //Which call this tool message answers
    var toolName: String?
    var stats: MessageStats?
    var modelName: String?
    var date = Date()
    var error: String?
    var denied: Bool?
    var overflow: ContextOverflow?
    var versions: [MessageVersion]? //On a user message, every version including the one showing
    var versionIndex: Int?
    var pictures: [ChatPicture]?
    var documents: [ChatDocument]?
    var isJSON: Bool? //nil unless JSON only was asked for

    init(role: ChatRole, content: String = "", pictures: [ChatPicture]? = nil, documents: [ChatDocument]? = nil)
    {
        self.role = role
        self.content = content
        self.pictures = (pictures ?? []).isEmpty ? nil : pictures
        self.documents = (documents ?? []).isEmpty ? nil : documents
    }

    var isStarting: Bool { content.isEmpty && (reasoning ?? "").isEmpty }

    var isEmptyReply: Bool
    {
        role == .assistant && content.isEmpty && (toolCalls ?? []).isEmpty
    }
}

struct Conversation: Codable, Equatable, Identifiable
{
    var id = UUID()
    var title = "New chat"
    var created = Date()
    var updated = Date()
    var systemPrompt: String?
    var messages: [ChatMessage] = []
    var firstSentID: UUID? //Messages before this stay on screen but are not sent
    var countStale: Bool? //True when the engine's last count is out of date
    var thinkingOff: Bool?
    var thinkingLevel: String?
    var thinkingLimit: Int? //Tokens, nil is automatic
    var sampling: SamplingSettings?
    var replyFormat: ReplyFormat?
    var preset: ChatPreset?

    func matches(_ query: String) -> Bool
    {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return true }
        if title.localizedCaseInsensitiveContains(needle) { return true }
        return messages.contains
        { message in
            message.role != .tool && (message.content.localizedCaseInsensitiveContains(needle)
                || (message.pictures ?? []).contains { $0.name.localizedCaseInsensitiveContains(needle) }
                || (message.documents ?? []).contains { $0.name.localizedCaseInsensitiveContains(needle) })
        }
    }

    func snippet(for query: String, length: Int = 60) -> String?
    {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if needle.isEmpty { return nil }
        for message in messages where message.role != .tool
        {
            guard let range = message.content.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) else
            {
                if let picture = (message.pictures ?? []).first(where: { $0.name.localizedCaseInsensitiveContains(needle) }) { return "Picture: " + picture.name }
                if let document = (message.documents ?? []).first(where: { $0.name.localizedCaseInsensitiveContains(needle) }) { return "Document: " + document.name }
                continue
            }
            let text = message.content
            let before = text.distance(from: text.startIndex, to: range.lowerBound)
            let start = text.index(range.lowerBound, offsetBy: -min(before, length / 3))
            let end = text.index(start, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
            let piece = text[start..<end].split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return (start > text.startIndex ? "..." : "") + piece + (end < text.endIndex ? "..." : "")
        }
        return nil
    }

    static func title(from text: String) -> String
    {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return "New chat" }
        return trimmed.count > 48 ? String(trimmed.prefix(48)) + "..." : trimmed
    }

    static func title(from text: String, pictures: [ChatPicture], documents: [ChatDocument] = []) -> String
    {
        let files = documents.map(\.name) + pictures.map(\.name)
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || files.isEmpty { return title(from: text) }
        let name = (files[0] as NSString).deletingPathExtension
        return title(from: files.count > 1 ? "\(name) and \(files.count - 1) more" : name)
    }

    var sentMessages: [ChatMessage]
    {
        guard let firstSentID, let index = messages.firstIndex(where: { $0.id == firstSentID }) else { return messages }
        return Array(messages[index...])
    }

    var firstSentIndex: Int?
    {
        guard let firstSentID, let index = messages.firstIndex(where: { $0.id == firstSentID }), index > 0 else { return nil }
        return index
    }

    var contextTokens: Int?
    {
        for message in messages.reversed()
        {
            if message.role == .user { return nil } //Nothing has been counted since this was sent
            if message.role == .assistant, let tokens = message.stats?.contextTokens { return tokens }
        }
        return nil
    }

    //nil keeps the old text, pictures or documents
    @discardableResult
    mutating func startNewVersion(of messageID: UUID, newContent: String?, newPictures: [ChatPicture]? = nil, newDocuments: [ChatDocument]? = nil) -> Bool
    {
        guard let index = messages.firstIndex(where: { $0.id == messageID && $0.role == .user }) else { return false }
        let tail = Array(messages[(index + 1)...])
        let old = MessageVersion(content: messages[index].content, tail: tail, pictures: messages[index].pictures, documents: messages[index].documents)
        let pictures = newPictures.map { $0.isEmpty ? nil : $0 } ?? old.pictures
        let documents = newDocuments.map { $0.isEmpty ? nil : $0 } ?? old.documents
        var versions = messages[index].versions ?? []
        var showing = messages[index].versionIndex ?? 0
        if versions.isEmpty
        {
            versions = [old]
            showing = 0
        }
        else if versions.indices.contains(showing)
        {
            versions[showing] = old
        }
        //A failed attempt with the same text is not worth keeping
        let worthKeeping = tail.contains { !$0.isEmptyReply } || (newContent != nil && newContent != old.content) || pictures != old.pictures || documents != old.documents
        if !worthKeeping, versions.indices.contains(showing) { versions.remove(at: showing) }

        messages.removeSubrange((index + 1)...)
        if let newContent { messages[index].content = newContent }
        messages[index].pictures = pictures
        messages[index].documents = documents
        versions.append(MessageVersion(content: messages[index].content, pictures: pictures, documents: documents))
        messages[index].versions = versions.count > 1 ? versions : nil
        messages[index].versionIndex = versions.count > 1 ? versions.count - 1 : nil
        dropStaleCut()
        return true
    }

    @discardableResult
    mutating func showVersion(_ target: Int, of messageID: UUID) -> Bool
    {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              var versions = messages[index].versions, versions.indices.contains(target) else { return false }
        let showing = messages[index].versionIndex ?? versions.count - 1
        if showing == target { return true }
        if versions.indices.contains(showing)
        {
            versions[showing] = MessageVersion(content: messages[index].content, tail: Array(messages[(index + 1)...]),
                                               pictures: messages[index].pictures, documents: messages[index].documents)
        }
        messages.removeSubrange((index + 1)...)
        messages[index].content = versions[target].content
        messages[index].pictures = versions[target].pictures
        messages[index].documents = versions[target].documents
        messages.append(contentsOf: versions[target].tail)
        versions[target].tail = [] //The live copy is in the conversation now
        messages[index].versions = versions
        messages[index].versionIndex = target
        dropStaleCut()
        return true
    }

    private mutating func dropStaleCut()
    {
        if let firstSentID, !messages.contains(where: { $0.id == firstSentID }) { self.firstSentID = nil }
    }
}

enum ChatGroups
{
    static let TITLES = ["Today", "Yesterday", "Earlier this week", "Earlier"]

    static func title(for date: Date, now: Date = Date(), calendar: Calendar = .current) -> String
    {
        let today = calendar.startOfDay(for: now)
        if date >= today { return TITLES[0] }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), date >= yesterday { return TITLES[1] }
        if let week = calendar.dateInterval(of: .weekOfYear, for: now), date >= week.start { return TITLES[2] }
        return TITLES[3]
    }

    static func grouped(_ conversations: [Conversation], now: Date = Date(), calendar: Calendar = .current) -> [(title: String, chats: [Conversation])]
    {
        var byTitle: [String: [Conversation]] = [:]
        for conversation in conversations
        {
            byTitle[title(for: conversation.updated, now: now, calendar: calendar), default: []].append(conversation)
        }
        return TITLES.compactMap { title in byTitle[title].map { (title, $0) } }
    }
}

struct ToolPairs: Equatable
{
    private(set) var answers: [UUID: [String: ChatMessage]] = [:] //By the reply's id, then the call's id
    private(set) var paired: Set<UUID> = []

    init(_ messages: [ChatMessage])
    {
        for (index, message) in messages.enumerated()
        {
            guard message.role == .assistant, let calls = message.toolCalls, !calls.isEmpty else { continue }
            let wanted = Set(calls.map { $0.id })
            var found: [String: ChatMessage] = [:]
            for candidate in messages[(index + 1)...]
            {
                guard candidate.role == .tool else { break }
                guard let id = candidate.toolCallID, wanted.contains(id), found[id] == nil else { continue }
                found[id] = candidate
                paired.insert(candidate.id)
            }
            answers[message.id] = found
        }
    }

    func answer(to call: ToolCall, in reply: ChatMessage) -> ChatMessage?
    {
        answers[reply.id]?[call.id]
    }
}

enum ContextPolicy
{
    static let WARN_AT = 0.8 //Fraction of the context
    static let KEEP_AFTER_TRIM = 0.5 //Aims well below the limit so it is not needed again every turn

    enum Level: Equatable
    {
        case fine
        case nearlyFull
        case full
    }

    static func level(used: Int, contextLength: Int) -> Level
    {
        guard contextLength > 0, used > 0 else { return .fine }
        let fraction = Double(used) / Double(contextLength)
        if fraction >= 0.97 { return .full }
        return fraction >= WARN_AT ? .nearlyFull : .fine
    }

    //Only used to choose where to cut, never shown
    static func roughTokens(_ message: ChatMessage) -> Int
    {
        var characters = message.content.count + 16
        for call in message.toolCalls ?? [] { characters += call.name.count + call.arguments.count + 24 }
        let pictures = (message.pictures ?? []).reduce(0) { $0 + $1.roughTokens }
        let documents = (message.documents ?? []).reduce(0) { $0 + $1.roughTokens }
        return characters / 3 + 1 + pictures + documents
    }

    //Shares the engine's counts between messages, or uses the rough figure where there are none
    static func tokenShares(_ messages: [ChatMessage]) -> [Int]
    {
        var shares = messages.map { roughTokens($0) }
        var countedUpTo = 0
        var countedTotal = 0
        for (index, message) in messages.enumerated()
        {
            guard message.role == .assistant, let total = message.stats?.contextTokens, total > countedTotal else { continue }
            let span = countedUpTo...index
            let rough = span.reduce(0) { $0 + shares[$1] }
            let real = total - countedTotal
            var given = 0
            for position in span
            {
                let part = position == index ? real - given : real * shares[position] / max(rough, 1)
                shares[position] = max(part, 0)
                given += shares[position]
            }
            countedUpTo = index + 1
            countedTotal = total
        }
        return shares
    }

    //Only cuts at a user message, so a tool call is never parted from its result
    static func cut(messages: [ChatMessage], contextLength: Int) -> Int?
    {
        let starts = messages.indices.filter { $0 > 0 && messages[$0].role == .user }
        guard !starts.isEmpty, contextLength > 0 else { return nil }
        let shares = tokenShares(messages)
        let target = Int(Double(contextLength) * KEEP_AFTER_TRIM)
        for start in starts
        {
            let kept = shares[start...].reduce(0, +)
            if kept <= target { return start }
        }
        return starts.last
    }
}

final class ConversationStore
{
    let folder: URL

    init(folder: URL = AppInfo.conversationsFolder)
    {
        self.folder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private var encoder: JSONEncoder
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private var decoder: JSONDecoder
    {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private func file(_ id: UUID) -> URL
    {
        folder.appendingPathComponent("\(id.uuidString).json")
    }

    func loadAll() -> [Conversation]
    {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var result: [Conversation] = []
        for file in files where file.pathExtension == "json"
        {
            guard let data = try? Data(contentsOf: file),
                  let conversation = try? decoder.decode(Conversation.self, from: data)
            else { continue } //A damaged file is skipped, not deleted
            result.append(conversation)
        }
        return result.sorted { $0.updated > $1.updated }
    }

    func save(_ conversation: Conversation)
    {
        guard let data = try? encoder.encode(conversation) else { return }
        try? data.write(to: file(conversation.id), options: .atomic)
    }

    func delete(_ id: UUID)
    {
        try? FileManager.default.removeItem(at: file(id))
        pictures.removeAll(of: id)
        documents.removeAll(of: id)
    }

    var pictures: PictureStore { PictureStore(folder: folder) }
    var documents: DocumentStore { DocumentStore(folder: folder) }
}

import Foundation

//Works out what a model can do from its files, never from its name

enum ChatTemplate
{
    static func takesPictures(_ template: String?) -> Bool
    {
        has(template, ["image_pad", "image_url", "<image", "<|image", "<start_of_image>", "[IMG]", "'image'", "\"image\""])
    }

    static func thinks(_ template: String?) -> Bool
    {
        has(template, ["enable_thinking", "<think>", "reasoning_content"])
    }

    static func usesTools(_ template: String?) -> Bool
    {
        has(template, ["tools", "tool_call"])
    }

    //Some templates never look at the word that switches thinking off
    static func canSwitchThinking(_ template: String?, offRequestBody: [String: JSONValue]?) -> Bool
    {
        guard let body = offRequestBody, !body.isEmpty, thinks(template) else { return false }
        guard body.count == 1, let words = body["chat_template_kwargs"]?.objectValue else { return true }
        return has(template, Array(words.keys))
    }

    //Some templates refuse the whole chat over a level they do not know
    static func thinkingLevels(_ template: String?) -> ThinkingLevels?
    {
        guard let template, template.contains("reasoning_effort") else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let known = levels[template] { return known }
        let answer = ThinkingLevels(template: template)
        levels[template] = .some(answer)
        return answer
    }
    private static var levels: [String: ThinkingLevels?] = [:]

    //The message box asks at every key, so each answer is kept
    private struct Question: Hashable
    {
        var template: String
        var marks: [String]
    }
    private static var answers: [Question: Bool] = [:]
    private static let lock = NSLock()

    private static func has(_ template: String?, _ marks: [String]) -> Bool
    {
        guard let template else { return false }
        let question = Question(template: template, marks: marks)
        lock.lock()
        defer { lock.unlock() }
        if let known = answers[question] { return known }
        let answer = marks.contains { template.contains($0) }
        answers[question] = answer
        return answer
    }
}

struct ThinkingLevels: Equatable
{
    var words: [String]
    var usual: String?

    private static let NAMES = [("minimal", "Minimal"), ("low", "Low"), ("medium", "Medium"), ("high", "High"), ("xhigh", "Extra high"), ("max", "Maximum")]

    static func name(_ word: String) -> String
    {
        NAMES.first { $0.0 == word }?.1 ?? word
    }

    init?(template: String)
    {
        guard let list = ThinkingLevels.first(#"reasoning_effort\s+(?:not\s+)?in\s*[(\[]([^)\]]*)[)\]]"#, in: template) else { return nil }
        let accepted = Set(list.split(separator: ",").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n'\"")) })
        words = ThinkingLevels.NAMES.map(\.0).filter { accepted.contains($0) }
        if words.count < 2 { return nil }
        usual = ThinkingLevels.first(#"reasoning_effort\s+if\s[^%}]*?else\s*['"](\w+)['"]"#, in: template).flatMap { [words] in words.contains($0) ? $0 : nil }
    }

    private static func first(_ pattern: String, in text: String) -> String?
    {
        guard let search = try? NSRegularExpression(pattern: pattern),
              let match = search.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    //Nothing is sent for the usual level
    func request(_ word: String?) -> [String: JSONValue]
    {
        guard let word, word != usual, words.contains(word) else { return [:] }
        return ["chat_template_kwargs": .object(["reasoning_effort": .string(word)])]
    }
}

struct ModelAbilities: Equatable
{
    enum Vision: Equatable
    {
        case none
        case ready
        case fileMissing
    }

    var vision = Vision.none
    var thinks = false
    var usesTools = false

    var isEmpty: Bool { vision == .none && !thinks && !usesTools }

    init()
    {
    }

    init(_ model: LocalModel)
    {
        let template = model.info?.chatTemplate
        vision = model.pictureReader != nil ? .ready : ChatTemplate.takesPictures(template) ? .fileMissing : .none
        thinks = ChatTemplate.thinks(template)
        usesTools = ChatTemplate.usesTools(template)
    }

    //The page may say it reads pictures when the converted files cannot
    init(repository info: HFRepoInfo?, extras: [HFModelFile])
    {
        guard let info else { return }
        vision = info.readsImages && extras.contains { $0.kind == .projector } ? .ready : .none
        thinks = ChatTemplate.thinks(info.chatTemplate)
        usesTools = ChatTemplate.usesTools(info.chatTemplate)
    }
}

extension GGUFInfo
{
    var takesPictures: Bool { ChatTemplate.takesPictures(chatTemplate) }
}

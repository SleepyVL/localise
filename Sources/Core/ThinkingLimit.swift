import Foundation

//Some models can fill the whole context with thinking, so the engine stops them at a limit
struct ThinkingLimit: Equatable
{
    static let CHOICES = [1000, 3000, 6000, 12000] //Tokens
    static let NONE = 0
    static let LEAST = 256
    static let CUT_SHORT = "That is enough planning. I will write the complete answer now." //Added to the end of thinking that was stopped

    var choice: Int?
    var contextLength: Int
    var limitKey: String
    var messageKey: String?
    var countStale = false

    //Half of the free context is kept for the answer, and nil sends nothing
    static func tokens(choice: Int?, contextLength: Int, used: Int) -> Int?
    {
        if choice == NONE || contextLength <= 0 { return nil }
        let room = max((contextLength - used) / 2, LEAST)
        return min(choice ?? room, room)
    }

    func request(used: Int) -> [String: JSONValue]
    {
        guard let tokens = ThinkingLimit.tokens(choice: choice, contextLength: contextLength, used: used) else { return [:] }
        var fields: [String: JSONValue] = [limitKey: .number(Double(tokens))]
        if let messageKey { fields[messageKey] = .string("\n\n" + ThinkingLimit.CUT_SHORT) }
        return fields
    }

    //The engine's last count, plus a guess for what came after
    static func roughlyUsed(systemPrompt: String?, history: [ChatMessage], tools: [ToolSpec], trustCountsFrom: Int = 0) -> Int
    {
        func rough(_ messages: ArraySlice<ChatMessage>) -> Int
        {
            messages.reduce(0) { $0 + ContextPolicy.roughTokens($1) + ($1.reasoning?.count ?? 0) / 3 }
        }
        for index in history.indices.reversed() where index >= trustCountsFrom
        {
            if history[index].role == .assistant, let counted = history[index].stats?.contextTokens { return counted + rough(history[(index + 1)...]) }
        }
        let offered = tools.reduce(0) { $0 + $1.name.count + $1.description.count + $1.parameters.text().count }
        return rough(history[...]) + ((systemPrompt?.count ?? 0) + offered) / 3
    }

    static func name(_ choice: Int?) -> String
    {
        guard let choice else { return "Automatic" }
        return choice == NONE ? "No limit" : "\(choice.formatted(.number.locale(Locale(identifier: "en_GB")))) tokens"
    }

    static func cutShort(_ reasoning: String) -> Bool
    {
        reasoning.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(CUT_SHORT)
    }
}

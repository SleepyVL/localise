import Foundation

enum ReplyStyle: String, CaseIterable, Identifiable
{
    case own, exact, creative

    static let EXACT_TEMPERATURE = 0.2
    static let CREATIVE_TEMPERATURE = 1.1

    var id: String { rawValue }

    var name: String
    {
        switch self
        {
        case .own: return "Model's own"
        case .exact: return "Exact"
        case .creative: return "Creative"
        }
    }

    //nil leaves it to the model file and the engine
    var temperature: Double?
    {
        switch self
        {
        case .own: return nil
        case .exact: return ReplyStyle.EXACT_TEMPERATURE
        case .creative: return ReplyStyle.CREATIVE_TEMPERATURE
        }
    }

    static func of(sent temperature: Double?) -> ReplyStyle?
    {
        allCases.first
        { style in
            guard let temperature, let own = style.temperature else { return temperature == nil && style.temperature == nil }
            return abs(temperature - own) < 0.0001
        }
    }

    func applied(to sampling: SamplingSettings?) -> SamplingSettings?
    {
        var changed = sampling ?? SamplingSettings()
        changed.temperature = temperature
        return changed == SamplingSettings() ? nil : changed
    }
}

enum ChatMemory: String, CaseIterable, Identifiable
{
    case short, normal, long

    static let SHORT_LENGTH = 8192 //A thinking model can use nearly this much before it answers

    var id: String { rawValue }

    var name: String
    {
        switch self
        {
        case .short: return "Short"
        case .normal: return "Normal"
        case .long: return "Very long"
        }
    }
}

struct ChatMemoryLengths: Equatable
{
    var normal: Int
    var short: Int?
    var long: Int?
    var atLimit: Bool

    //fits says if this Mac has the memory for that length
    init(normal: Int, limit: Int, fits: (Int) -> Bool)
    {
        self.normal = normal
        let steps = ContextChoice.steps(upTo: limit)
        atLimit = !steps.contains { $0 > normal }
        short = steps.last { $0 < normal && $0 <= ChatMemory.SHORT_LENGTH }
        long = steps.reversed().first { $0 > normal && fits($0) }
    }

    func length(_ memory: ChatMemory) -> Int?
    {
        switch memory
        {
        case .short: return short
        case .normal: return nil
        case .long: return long
        }
    }

    func offers(_ memory: ChatMemory) -> Bool { memory == .normal || length(memory) != nil }

    //nil when it was set by hand to something else
    func choice(for saved: Int?) -> ChatMemory?
    {
        guard let saved, saved != normal else { return .normal }
        return ChatMemory.allCases.first { length($0) == saved }
    }
}

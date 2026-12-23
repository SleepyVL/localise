import Foundation

struct ModelUse: Codable, Equatable
{
    var lastLoaded: Date
    var seconds: Double? //How long that load took
    var way: String? //The engine and the layering, as another way takes another time
}

enum ModelOrder: String, Codable, CaseIterable, Identifiable
{
    case recent
    case size
    case added

    var id: String { rawValue }

    var label: String
    {
        switch self
        {
        case .recent: return "Recently used"
        case .size: return "Size"
        case .added: return "Date added"
        }
    }
}

enum ModelPicking
{
    static let ABOUT_FROM = 2.0 //Seconds. A quicker load is over before a figure could be read

    static func filtered(_ models: [LocalModel], by typed: String) -> [LocalModel]
    {
        let words = typed.split(whereSeparator: { $0.isWhitespace })
        if words.isEmpty { return models }
        return models.filter
        { model in
            let text = [model.displayName, model.readableName, model.publisher, model.repository, model.quantisation, model.info?.architecture ?? "", model.sizeLabel].joined(separator: " ")
            return words.allSatisfy { text.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    static func ordered(_ models: [LocalModel], by order: ModelOrder, uses: [String: ModelUse], lastID: String? = nil) -> [LocalModel]
    {
        func rank(_ model: LocalModel) -> Double
        {
            switch order
            {
            case .recent:
                if let use = uses[model.id] { return use.lastLoaded.timeIntervalSinceReferenceDate }
                //Loaded before dates were kept, so it goes after the ones with a date
                return model.id == lastID ? -Double.greatestFiniteMagnitude / 2 : -.infinity
            case .size: return Double(model.sizeBytes)
            case .added: return model.added?.timeIntervalSinceReferenceDate ?? -.infinity
            }
        }
        return models.sorted
        { first, second in
            let (one, two) = (rank(first), rank(second))
            if one != two { return one > two }
            let names = first.displayName.localizedStandardCompare(second.displayName)
            return names == .orderedSame ? first.id < second.id : names == .orderedAscending
        }
    }

    static func starting(_ models: [LocalModel], uses: [String: ModelUse], lastID: String?) -> LocalModel?
    {
        let whole = models.filter { $0.canBeLoaded }
        let used = whole.filter { uses[$0.id] != nil || $0.id == lastID }
        return ordered(used, by: .recent, uses: uses, lastID: lastID).first ?? (whole.count == 1 ? whole[0] : nil)
    }

    //Option turns the setting round for one pick
    static func opensSettings(settingsFirst: Bool, option: Bool) -> Bool
    {
        settingsFirst != option
    }

    static func expectedSeconds(_ use: ModelUse?, way: String) -> Int?
    {
        guard let use, use.way == way, let seconds = use.seconds, seconds >= ABOUT_FROM else { return nil }
        return Int(seconds.rounded())
    }

    static func loadingWords(step: String, progress: Double, seconds: Int, expected: Int?) -> String
    {
        let doing = progress > 0 ? "\(step) \(Int(min(progress, 1) * 100))%" : step
        guard let expected, seconds <= expected else { return "\(doing) · \(seconds) s" }
        return "\(doing) · \(seconds) of about \(expected) s"
    }
}

extension LocalModel
{
    var canBeLoaded: Bool { isReady && info?.loadBlocker == nil }

    var sizeLabel: String { info?.metadata["general.size_label"]?.stringValue ?? "" }
}

enum ContextChoice
{
    static func parse(_ typed: String) -> Int?
    {
        var text = typed.lowercased().filter { !$0.isWhitespace && $0 != "," }
        var times = 1
        if text.hasSuffix("k")
        {
            text.removeLast()
            times = 1024
        }
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(text), value <= Int.max / 1024 else { return nil }
        return value * times
    }

    static let ROUND_ONE = 102_400
    static let LONGEST_LISTED = 262_144
    static let LONGEST = 1_048_576 //Each model still stops at what it was trained for

    static func steps(upTo limit: Int) -> [Int]
    {
        let steps = FitCalculator.contextSteps(upTo: limit)
        return limit > ROUND_ONE ? (steps + [ROUND_ONE]).sorted() : steps
    }

    static func clamped(_ value: Int, limit: Int) -> Int
    {
        max(min(value, limit), min(FitCalculator.MINIMUM_CONTEXT, limit))
    }

    //A length typed by hand falls between two steps
    static func position(of value: Int, in steps: [Int]) -> Double
    {
        guard let first = steps.first, let last = steps.last, value > first else { return 0 }
        if value >= last { return Double(steps.count - 1) }
        let above = steps.firstIndex { $0 > value } ?? steps.count - 1
        let (low, high) = (Double(steps[above - 1]), Double(steps[above]))
        return Double(above - 1) + (log2(Double(value)) - log2(low)) / (log2(high) - log2(low))
    }
}

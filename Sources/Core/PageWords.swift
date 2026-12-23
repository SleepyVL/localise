import Foundation

//How the pages describe a model, a server or a skill in plain words

enum PageWords
{
    static func lastUsed(_ date: Date?, now: Date = Date(), calendar: Calendar = .current) -> String
    {
        guard let date else { return "Not used yet" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days
        {
        case ...0: return "Used today"
        case 1: return "Used yesterday"
        case 2...6: return "Used \(days) days ago"
        case 7...13: return "Used last week"
        case 14...59: return "Used \(days / 7) weeks ago"
        case 60...364: return "Used \(days / 30) months ago"
        default: return "Used over a year ago"
        }
    }

    //This must never promise more than the settings do
    static func asking(_ settings: ToolSettings) -> String
    {
        var without: [String] = []
        let files = settings.files
        if files.on && !files.folders.isEmpty { without.append(files.saveWithoutAsking ? "reading and saving in the folders you chose" : "reading in the folders you chose") }
        let allowed = settings.alwaysAllowed.count
        if allowed > 0 { without.append("the \(count(allowed, "tool")) you always allow") }
        if without.isEmpty { return "It asks you first, every time, unless you say otherwise." }
        return "It asks you first, except for \(without.joined(separator: " and "))."
    }

    static func server(_ state: MCPManager.ServerState, context: Int?) -> String
    {
        switch state.status
        {
        case .off: return "Off"
        case .starting: return "Starting"
        case .failed(let reason): return "Not working: \(reason)"
        case .running:
            let (on, all) = (state.activeTools.count, state.tools.count)
            if all == 0 { return "Ready, but it offers nothing to do" }
            var text = on == all ? "Ready. \(count(all, "thing")) it can do" : "Ready. \(on) of its \(all) things are on"
            if let context, context > 0, TokenEstimate.server(state) * 10 > context { text += ". Uses \(share(TokenEstimate.server(state), of: context))" }
            return text
        }
    }

    static func skill(_ name: String) -> String
    {
        guard !name.contains(where: { $0.isUppercase || $0.isWhitespace }) else { return name }
        let words = name.split(whereSeparator: { "-_".contains($0) }).map { INITIALS.contains(String($0)) ? $0.uppercased() : String($0) }
        let text = words.joined(separator: " ")
        return text.isEmpty ? name : text.prefix(1).uppercased() + text.dropFirst()
    }

    private static let INITIALS: Set<String> = ["ai", "api", "css", "csv", "glsl", "gsap", "html", "mcp", "pdf", "sql", "ui", "ux"]

    static func firstSentence(_ text: String) -> String
    {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        guard let end = line.range(of: ". ") else { return line.hasSuffix(".") ? String(line.dropLast()) : line }
        return String(line[..<end.lowerBound])
    }

    static func network(key: Bool, now: Bool) -> String
    {
        (now ? "Anything on your network can use the open model" : "From the next time a model opens, anything on your network can use it") + (key ? " if it sends the API key." : ", with no password.")
    }

    static func models(_ sound: Int, broken: Int) -> String
    {
        if broken == 0 { return count(sound, "model") }
        return sound == 0 ? count(broken, "model that", "models that") + " cannot be opened" : "\(count(sound, "model")) and \(broken.formatted()) that cannot be opened"
    }

    static func count(_ number: Int, _ one: String, _ many: String? = nil) -> String
    {
        "\(number.formatted()) \(number == 1 ? one : many ?? one + "s")"
    }

    static func share(_ tokens: Int, of context: Int?) -> String
    {
        guard let context, context > 0 else { return "about \(tokens.formatted()) tokens" }
        let percent = Double(tokens) / Double(context) * 100
        if percent < 1 { return "less than 1% of a chat's memory" }
        return "about \(Int(percent.rounded()))% of a chat's memory"
    }
}

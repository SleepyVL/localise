import Foundation

//Security: a tool's result is only ever passed to the model, so no words in it can approve a call

enum TokenEstimate
{
    //Measured averages, and other models will differ a little
    static let TEXT_CHARACTERS_PER_TOKEN = 4.0
    static let JSON_CHARACTERS_PER_TOKEN = 3.9
    static let TOOLS_PREAMBLE_TOKENS = 80

    static func text(_ text: String) -> Int
    {
        text.isEmpty ? 0 : max(1, Int((Double(text.utf8.count) / TEXT_CHARACTERS_PER_TOKEN).rounded()))
    }

    static func definition(name: String, description: String, schema: JSONValue) -> Int
    {
        let function = JSONValue.object(["name": .string(name), "description": .string(description), "parameters": schema])
        let written = JSONValue.object(["type": .string("function"), "function": function]).text()
        return max(1, Int((Double(written.utf8.count) / JSON_CHARACTERS_PER_TOKEN).rounded()))
    }

    static func definitions(_ specs: [ToolSpec]) -> Int
    {
        specs.reduce(0) { $0 + definition(name: $1.name, description: $1.description, schema: $1.parameters) }
    }

    static func tools(_ specs: [ToolSpec]) -> Int
    {
        specs.isEmpty ? 0 : TOOLS_PREAMBLE_TOKENS + definitions(specs)
    }

    static func server(_ state: MCPManager.ServerState) -> Int
    {
        state.activeTools.reduce(0)
        {
            $0 + definition(name: ToolNaming.modelName(server: state.server.name, tool: $1.name), description: $1.description, schema: $1.inputSchema)
        }
    }

    static func tool(_ tool: MCPTool, server: String) -> Int
    {
        definition(name: ToolNaming.modelName(server: server, tool: tool.name), description: tool.description, schema: tool.inputSchema)
    }
}

//A long result could fill a small context, and then every later message fails
enum ToolResultLimit
{
    static let DEFAULT_TOKENS = 2000
    static let CHOICES = [500, 1000, 2000, 4000, 8000, 16000, 0] //0 means no limit

    static func label(_ tokens: Int) -> String
    {
        tokens == 0 ? "No limit" : "About \(tokens.formatted()) tokens"
    }

    static func apply(_ text: String, limitTokens: Int) -> String
    {
        guard limitTokens > 0 else { return text }
        let limit = Int(Double(limitTokens) * TokenEstimate.TEXT_CHARACTERS_PER_TOKEN)
        let total = text.count
        guard total > limit else { return text }
        var kept = String(text.prefix(limit))
        //End on a whole line when one finishes near the cut
        if let lineEnd = kept.lastIndex(of: "\n"), kept.distance(from: lineEnd, to: kept.endIndex) < 200, lineEnd > kept.startIndex
        {
            kept = String(kept[..<lineEnd])
        }
        let dropped = total - kept.count
        return kept + CUT_MARK + "\(total.formatted()) characters long and the last \(dropped.formatted()) were left out to fit the context. If the rest is needed, call the tool again asking for a smaller part.]"
    }

    static let CUT_MARK = "\n\n[Result cut here. It was "

    struct Cut: Equatable
    {
        var total: Int
        var dropped: Int
    }

    //The note at the end is the only record of the cut
    static func cut(in text: String) -> Cut?
    {
        guard text.hasSuffix("]"), let mark = text.range(of: CUT_MARK, options: .backwards) else { return nil }
        let parts = text[mark.upperBound...].components(separatedBy: " characters long and the last ")
        guard parts.count == 2, let end = parts[1].range(of: " were left out") else { return nil }
        guard let total = Int(parts[0].filter { $0.isNumber }), let dropped = Int(parts[1][..<end.lowerBound].filter { $0.isNumber }),
              dropped > 0, dropped <= total else { return nil }
        return Cut(total: total, dropped: dropped)
    }
}

//Security: tied to this exact tool and server, so if either changes the user is asked again
struct AllowedTool: Codable, Equatable, Identifiable
{
    var server: String
    var tool: String
    var serverPrint: String
    var toolPrint: String

    var id: String { ToolNaming.permissionKey(server: server, tool: tool) }
}

struct ToolSettings: Codable, Equatable
{
    var resultLimitTokens = ToolResultLimit.DEFAULT_TOKENS
    var alwaysAllowed: [AllowedTool] = []
    var files = FileSettings()

    static var file: URL { AppInfo.dataFolder.appendingPathComponent("tools.json") }

    init()
    {
    }

    init(from decoder: Decoder) throws
    {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        resultLimitTokens = max(0, try container.decodeIfPresent(Int.self, forKey: .resultLimitTokens) ?? ToolResultLimit.DEFAULT_TOKENS)
        alwaysAllowed = (try? container.decodeIfPresent([AllowedTool].self, forKey: .alwaysAllowed)) ?? []
        files = (try? container.decodeIfPresent(FileSettings.self, forKey: .files)) ?? FileSettings()
    }

    static func load(from file: URL = ToolSettings.file) -> ToolSettings
    {
        guard let data = try? Data(contentsOf: file), let settings = try? JSONDecoder().decode(ToolSettings.self, from: data) else
        {
            return ToolSettings()
        }
        return settings
    }

    func save(to file: URL = ToolSettings.file)
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(self) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }

    func allows(_ route: ToolRoute) -> Bool
    {
        alwaysAllowed.contains
        {
            $0.server == route.server.name && $0.tool == route.tool.name
                && $0.serverPrint == route.server.launchPrint && $0.toolPrint == route.tool.fingerprint
        }
    }

    mutating func allowAlways(_ route: ToolRoute)
    {
        forget(server: route.server.name, tool: route.tool.name)
        alwaysAllowed.append(AllowedTool(server: route.server.name, tool: route.tool.name,
                                         serverPrint: route.server.launchPrint, toolPrint: route.tool.fingerprint))
    }

    mutating func forget(server: String, tool: String)
    {
        alwaysAllowed.removeAll { $0.server == server && $0.tool == tool }
    }

    //A server that is only switched off keeps its choices
    @discardableResult
    mutating func dropStale(_ states: [MCPManager.ServerState]) -> [AllowedTool]
    {
        var dropped: [AllowedTool] = []
        alwaysAllowed.removeAll
        { entry in
            var stale = false
            if let state = states.first(where: { $0.server.name == entry.server })
            {
                if state.server.launchPrint != entry.serverPrint { stale = true }
                else if state.status == .running
                {
                    stale = state.tools.first { $0.name == entry.tool }?.fingerprint != entry.toolPrint
                }
            }
            else
            {
                stale = true
            }
            if stale { dropped.append(entry) }
            return stale
        }
        return dropped
    }
}

struct ArgumentReview: Equatable
{
    struct Row: Equatable, Identifiable
    {
        var name: String
        var value: String
        var characters: Int

        var id: String { name }
    }

    var rows: [Row] = []
    var warnings: [String] = []
    var value: JSONValue = .object([:]) //Exactly what the tool will be sent

    enum Reading: Equatable
    {
        case ok(ArgumentReview)
        case unusable(String)
    }

    //Security: shows hidden characters as <U+XXXX>, so a value cannot look like something else
    static func reveal(_ text: String) -> (text: String, found: Bool)
    {
        var result = ""
        var found = false
        var before: Unicode.Scalar?
        for scalar in text.unicodeScalars
        {
            defer { before = scalar }
            let value = scalar.value
            var hidden = false
            switch scalar.properties.generalCategory
            {
            case .control: hidden = !(value == 0x0A || value == 0x09)
            case .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate: hidden = true
            case .spaceSeparator: hidden = value != 0x20
            //Characters that draw nothing. U+FE0F is normal after an emoji
            default: hidden = value == 0x2800 || (scalar.properties.isDefaultIgnorableCodePoint && !(value == 0xFE0F && before?.properties.isEmoji == true))
            }
            if hidden
            {
                found = true
                result += "<U+" + String(value, radix: 16, uppercase: true).leftPadded(to: 4) + ">"
            }
            else
            {
                result.unicodeScalars.append(scalar)
            }
        }
        return (result, found)
    }

    static func read(_ arguments: String) -> Reading
    {
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        //A tool that takes nothing is often called with nothing
        if trimmed.isEmpty { return .ok(ArgumentReview()) }
        guard let parsed = JSONValue.parse(trimmed) else
        {
            return .unusable("The arguments for this tool call were not valid JSON, so it was not run. This can happen when a reply is cut short. Send the call again with the arguments as one complete JSON object.")
        }
        guard let object = parsed.objectValue else
        {
            return .unusable("The arguments for this tool call must be a JSON object such as {\"name\": \"value\"}, so it was not run.")
        }

        var review = ArgumentReview()
        review.value = parsed
        var hiddenFound = false
        var paddedFound = false
        for key in object.keys.sorted()
        {
            let item = object[key]!
            let raw = item.stringValue ?? item.text(pretty: true)
            if let text = item.stringValue, text != text.trimmingCharacters(in: .whitespacesAndNewlines) { paddedFound = true }
            let shownName = reveal(key)
            let shownValue = reveal(raw)
            if shownName.found || shownValue.found { hiddenFound = true }
            review.rows.append(Row(name: shownName.text, value: shownValue.text, characters: raw.count))
        }
        if hiddenFound { review.warnings.append("Some values hold characters that cannot be seen. They are shown as <U+...>.") }
        if paddedFound { review.warnings.append("A value starts or ends with spaces or line breaks.") }
        return .ok(review)
    }
}

extension String
{
    func leftPadded(to length: Int) -> String
    {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}

enum ToolGate
{
    enum Verdict: Equatable
    {
        case run(ToolRoute)
        case ask(ToolRoute, ArgumentReview)
        case refuse(String)
    }

    static func verdict(name: String, arguments: String, route: ToolRoute?, settings: ToolSettings) -> Verdict
    {
        guard let route else { return .refuse("There is no tool called \"\(name)\".") }
        switch ArgumentReview.read(arguments)
        {
        case .unusable(let reason):
            return .refuse(reason)
        case .ok(let review):
            return settings.allows(route) ? .run(route) : .ask(route, review)
        }
    }
}

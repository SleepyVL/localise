import Foundation

//Checks a JSON schema before it is sent, as llama-server can ignore or hang on a bad one
//The schema is sent as it was typed, because the model writes the fields in that order

extension ReplyFormat
{
    static let ANY_OBJECT = "{\"type\":\"object\"}"

    //An empty schema asks for nothing
    var typedSchema: String?
    {
        guard let schema else { return nil }
        let compact = ReplyFormat.compact(schema)
        return compact.isEmpty || compact == "{}" ? nil : compact
    }

    var requestText: String
    {
        "{\"json_schema\":{\"name\":\"reply\",\"schema\":\(typedSchema ?? ReplyFormat.ANY_OBJECT)},\"type\":\"json_schema\"}"
    }

    //Slow for a long schema, so keep the answer
    var check: SchemaCheck?
    {
        guard typedSchema != nil, let schema else { return nil }
        return SchemaCheck(schema)
    }

    static func compact(_ text: String) -> String
    {
        var result = String.UnicodeScalarView()
        var (inText, escaped) = (false, false)
        for scalar in text.unicodeScalars
        {
            if inText
            {
                if escaped { escaped = false }
                else if scalar == "\\" { escaped = true }
                else if scalar == "\"" { inText = false }
            }
            else
            {
                if scalar == " " || scalar == "\n" || scalar == "\r" || scalar == "\t" || scalar == "\u{FEFF}" { continue }
                if scalar == "\"" { inText = true }
            }
            result.append(scalar)
        }
        return String(result)
    }

    static func isJSON(_ text: String) -> Bool
    {
        StrictJSON.mistake(in: text) == nil
    }
}

//The system's reader allows a comma before a }, but the engine refuses it
struct StrictJSON
{
    static let DEEPEST = 500

    static func mistake(in text: String) -> Int?
    {
        var reader = StrictJSON(bytes: Array(text.utf8))
        reader.space()
        guard reader.value(depth: 0) else { return reader.place }
        reader.space()
        return reader.place == reader.bytes.count ? nil : reader.place
    }

    private var bytes: [UInt8]
    private var place = 0

    private init(bytes: [UInt8]) { self.bytes = bytes }

    private var next: UInt8? { place < bytes.count ? bytes[place] : nil }

    private mutating func take(_ character: Character) -> Bool
    {
        guard next == character.asciiValue else { return false }
        place += 1
        return true
    }

    private mutating func space()
    {
        while let byte = next, byte == 32 || byte == 9 || byte == 10 || byte == 13 { place += 1 }
    }

    private mutating func word(_ word: String) -> Bool
    {
        guard bytes[place...].starts(with: word.utf8) else { return false }
        place += word.utf8.count
        return true
    }

    private mutating func value(depth: Int) -> Bool
    {
        guard depth < StrictJSON.DEEPEST, let byte = next else { return false }
        switch Character(UnicodeScalar(byte))
        {
        case "{": return list(until: "}", depth: depth, named: true)
        case "[": return list(until: "]", depth: depth, named: false)
        case "\"": return text()
        case "t": return word("true")
        case "f": return word("false")
        case "n": return word("null")
        default: return number()
        }
    }

    private mutating func list(until end: Character, depth: Int, named: Bool) -> Bool
    {
        place += 1
        space()
        if take(end) { return true }
        while true
        {
            if named
            {
                guard next == 34, text() else { return false }
                space()
                guard take(":") else { return false }
                space()
            }
            guard value(depth: depth + 1) else { return false }
            space()
            if take(end) { return true }
            guard take(",") else { return false }
            space()
        }
    }

    private mutating func text() -> Bool
    {
        place += 1
        while let byte = next
        {
            if byte < 32 { return false } //A new line has to be written as \n
            place += 1
            if byte == 34 { return true }
            if byte == 92, !escape() { return false }
        }
        return false
    }

    private mutating func escape() -> Bool
    {
        guard let byte = next else { return false }
        place += 1
        if byte != 117 { return "\"\\/bfnrt".utf8.contains(byte) }
        guard let first = fourDigits() else { return false }
        if (0xDC00...0xDFFF).contains(first) { return false }
        guard (0xD800...0xDBFF).contains(first) else { return true }
        //Half of a character, so the other half has to follow
        guard take("\\"), take("u"), let second = fourDigits() else { return false }
        return (0xDC00...0xDFFF).contains(second)
    }

    private mutating func fourDigits() -> Int?
    {
        guard place + 4 <= bytes.count, bytes[place..<place + 4].allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return nil }
        defer { place += 4 }
        return Int(String(decoding: bytes[place..<place + 4], as: UTF8.self), radix: 16)
    }

    private mutating func digits() -> Bool
    {
        let start = place
        while let byte = next, (48...57).contains(byte) { place += 1 }
        return place > start
    }

    private mutating func number() -> Bool
    {
        _ = take("-")
        if !take("0"), !digits() { return false }
        if take("."), !digits() { return false }
        if take("e") || take("E")
        {
            if !take("+") { _ = take("-") }
            return digits()
        }
        return true
    }
}

struct SchemaCheck
{
    static let TYPES = ["object", "array", "string", "integer", "number", "boolean", "null"]
    static let DEEPEST = 128 //The engine stops at this many levels
    static let MOST_REPEATS = 1999
    //Without one of these every reply fits
    static let SHAPING: Set<String> = ["type", "properties", "additionalProperties", "items", "prefixItems", "$ref", "anyOf", "oneOf", "allOf",
                                       "enum", "const", "pattern", "minLength", "maxLength", "format"]
    static let NEVER_KEPT: Set<String> = ["not", "if", "then", "else", "minProperties", "maxProperties", "patternProperties", "propertyNames", "uniqueItems", "contains",
                                          "multipleOf", "dependentRequired", "dependentSchemas", "unevaluatedProperties", "unevaluatedItems"]
    static let FORMATS: Set<String> = ["date", "time", "date-time", "uuid", "uuid1", "uuid2", "uuid3", "uuid4", "uuid5"]

    static let LONGEST = 50_000 //Characters, as a huge schema keeps the engine busy for minutes

    private(set) var problem: String?
    private(set) var notKept: [String] = [] //What the engine will not hold the model to
    private var root = JSONValue.null
    private var seenReferences: Set<String> = []

    private struct Refusal: Error { var words: String }

    init(_ text: String)
    {
        do
        {
            if text.utf8.count > SchemaCheck.LONGEST { throw Refusal(words: "It is longer than \(SchemaCheck.LONGEST) characters, which is more than the app sends.") }
            root = try SchemaCheck.read(text)
            guard case .object(let object) = root else { throw Refusal(words: "A schema is a JSON object: it starts with { and ends with }.") }
            if SchemaCheck.SHAPING.isDisjoint(with: object.keys)
            {
                throw Refusal(words: "Nothing in it says what the reply should look like, such as \"type\" or \"properties\". An example of a reply is not a schema.")
            }
            try look(at: root, place: [], depth: 1)
        }
        catch { problem = (error as? Refusal)?.words ?? "The schema could not be read." }
        notKept = Array(Set(notKept)).sorted()
    }

    private static func read(_ text: String) throws -> JSONValue
    {
        //Some editors put this mark at the start of a file
        let text = text.replacingOccurrences(of: "\u{FEFF}", with: "")
        if let mistake = StrictJSON.mistake(in: text)
        {
            let quotes = text.contains("\u{201C}") || text.contains("\u{201D}") ? " It has curly quotes in it. JSON needs straight ones." : ""
            let line = text.utf8.prefix(mistake).filter { $0 == 10 }.count + 1
            throw Refusal(words: "This is not JSON: something is wrong or missing near line \(line).\(quotes)")
        }
        guard let value = JSONValue.parse(text) else { throw Refusal(words: "This is not JSON that can be read.") }
        return value
    }

    private static func at(_ place: [String]) -> String
    {
        place.isEmpty ? "" : "In \(place.suffix(4).joined(separator: ", ")): "
    }

    private mutating func look(at schema: JSONValue, place: [String], depth: Int) throws
    {
        let at = SchemaCheck.at(place)
        if depth > SchemaCheck.DEEPEST { throw Refusal(words: "It goes more than \(SchemaCheck.DEEPEST) levels deep, which is more than the engine takes.") }
        if schema == .bool(true) { throw Refusal(words: "\(at)not every engine takes true for a schema. {} means the same: anything goes.") }
        guard case .object(let object) = schema else { throw Refusal(words: "\(at)A schema was expected here, such as {\"type\": \"string\"}.") }

        if let reference = object["$ref"]
        {
            guard let path = reference.stringValue else { throw Refusal(words: "\(at)\"$ref\" has to be text.") }
            guard path.hasPrefix("#/") else { throw Refusal(words: "\(at)\"$ref\" can only point to a place in this schema, starting with #/.") }
            if !seenReferences.insert(path).inserted { return }
            guard let target = resolve(path) else { throw Refusal(words: "\(at)\"$ref\" points to \(path), which is not in the schema.") }
            return try look(at: target, place: [path], depth: depth + 1)
        }
        notKept += object.keys.filter { SchemaCheck.NEVER_KEPT.contains($0) }

        for key in ["oneOf", "anyOf"] where object["properties"] == nil && object[key] != nil
        {
            return try alternatives(object[key], key, place: place, depth: depth)
        }
        if case .array(let types)? = object["type"]
        {
            if types.isEmpty { throw Refusal(words: "\(at)\"type\" is an empty list.") }
            for type in types
            {
                var one = object
                one["type"] = type
                try look(at: .object(one), place: place, depth: depth + 1)
            }
            return
        }
        if object["const"] != nil { return }
        if let values = object["enum"]
        {
            guard let list = values.arrayValue, !list.isEmpty else { throw Refusal(words: "\(at)\"enum\" has to be a list with something in it.") }
            return
        }
        if let type = object["type"]
        {
            guard let name = type.stringValue else { throw Refusal(words: "\(at)\"type\" has to be text or a list of text.") }
            guard SchemaCheck.TYPES.contains(name) else
            {
                throw Refusal(words: "\(at)\"\(name.prefix(40))\" is not a type. The types are \(SchemaCheck.TYPES.joined(separator: ", ")).")
            }
        }
        let type = object["type"]?.stringValue
        let hasFields = object["properties"] != nil || (object["additionalProperties"] != nil && object["additionalProperties"] != .bool(true))
        if object["allOf"] != nil, (type == nil && !hasFields) || (type == "object" && !hasFields) || type == "string"
        {
            return try alternatives(object["allOf"], "allOf", place: place, depth: depth)
        }
        //Only checked where the engine looks
        notKept += ["oneOf", "anyOf", "allOf"].filter { object[$0] != nil }
        if type == "object" || (type == nil && hasFields) { try fields(of: object, place: place, depth: depth) }
        else if type == "array" || (type == nil && (object["items"] != nil || object["prefixItems"] != nil)) { try items(of: object, place: place, depth: depth) }
        else if type == "string" || (type == nil && ["pattern", "minLength", "maxLength", "format"].contains { object[$0] != nil }) { try text(object, place: place) }
        else if type == "integer" { try wholeNumber(object, place: place) }
        else if type == "number" { notKept += ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"].filter { object[$0] != nil }.map { "\($0) on a number" } }
    }

    private mutating func alternatives(_ value: JSONValue?, _ key: String, place: [String], depth: Int) throws
    {
        guard let list = value?.arrayValue, !list.isEmpty else { throw Refusal(words: "\(SchemaCheck.at(place))\"\(key)\" has to be a list of schemas.") }
        for (index, schema) in list.enumerated() { try look(at: schema, place: place + ["\(key) \(index + 1)"], depth: depth + 1) }
    }

    private mutating func fields(of object: [String: JSONValue], place: [String], depth: Int) throws
    {
        let at = SchemaCheck.at(place)
        if let properties = object["properties"]
        {
            guard let named = properties.objectValue else { throw Refusal(words: "\(at)\"properties\" has to be an object: a name and a schema for each field.") }
            for name in named.keys.sorted() { try look(at: named[name] ?? .null, place: place + [String(name.prefix(40))], depth: depth + 1) }
        }
        switch object["additionalProperties"]
        {
        case nil, .bool?: break
        case .object(let more)?: try look(at: .object(more), place: place + ["additionalProperties"], depth: depth + 1)
        default: throw Refusal(words: "\(at)\"additionalProperties\" has to be true, false or a schema.")
        }
    }

    private mutating func items(of object: [String: JSONValue], place: [String], depth: Int) throws
    {
        let key = object["items"] != nil ? "items" : "prefixItems"
        if case .array(let list)? = object[key]
        {
            for (index, schema) in list.enumerated() { try look(at: schema, place: place + ["\(key) \(index + 1)"], depth: depth + 1) }
            notKept += ["minItems", "maxItems"].filter { object[$0] != nil }
            return
        }
        if let item = object[key] { try look(at: item, place: place + [key], depth: depth + 1) }
        try counts(object, "minItems", "maxItems", place: place)
    }

    private mutating func text(_ object: [String: JSONValue], place: [String]) throws
    {
        let at = SchemaCheck.at(place)
        if let pattern = object["pattern"]
        {
            guard let words = pattern.stringValue else { throw Refusal(words: "\(at)\"pattern\" has to be text.") }
            guard (try? NSRegularExpression(pattern: words)) != nil else { throw Refusal(words: "\(at)the pattern \(words.prefix(60)) is not a valid one.") }
            if words.count < 2 || !words.hasPrefix("^") || !words.hasSuffix("$") { notKept.append("a pattern without ^ and $ round it") }
            if words.contains("(?") { notKept.append("a pattern with (? in it") }
        }
        if let format = object["format"]
        {
            guard let name = format.stringValue else { throw Refusal(words: "\(at)\"format\" has to be text.") }
            if !SchemaCheck.FORMATS.contains(name) { notKept.append("the format \(name.prefix(40))") }
        }
        try counts(object, "minLength", "maxLength", place: place)
    }

    private func counts(_ object: [String: JSONValue], _ least: String, _ most: String, place: [String]) throws
    {
        let at = SchemaCheck.at(place)
        for key in [least, most] where object[key] != nil
        {
            guard let count = object[key]?.wholeNumber, count >= 0 else { throw Refusal(words: "\(at)\"\(key)\" has to be a whole number, 0 or more.") }
        }
        let from = object[least]?.wholeNumber ?? 0
        if from > SchemaCheck.MOST_REPEATS { throw Refusal(words: "\(at)\"\(least)\" can be \(SchemaCheck.MOST_REPEATS) at most in this engine.") }
        if let to = object[most]?.wholeNumber, to < from { throw Refusal(words: "\(at)\"\(least)\" is more than \"\(most)\", so nothing would fit.") }
    }

    private func wholeNumber(_ object: [String: JSONValue], place: [String]) throws
    {
        let at = SchemaCheck.at(place)
        for key in ["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum"] where object[key] != nil
        {
            guard object[key]?.doubleValue != nil else { throw Refusal(words: "\(at)\"\(key)\" has to be a number.") }
        }
        let least = object["minimum"]?.doubleValue.map { $0.rounded(.up) } ?? object["exclusiveMinimum"]?.doubleValue.map { $0.rounded(.down) + 1 }
        let most = object["maximum"]?.doubleValue.map { $0.rounded(.down) } ?? object["exclusiveMaximum"]?.doubleValue.map { $0.rounded(.up) - 1 }
        if let least, let most, least > most { throw Refusal(words: "\(at)the least it may be is more than the most, so no number would fit.") }
    }

    private func resolve(_ path: String) -> JSONValue?
    {
        var target = root
        for step in path.dropFirst(2).split(separator: "/", omittingEmptySubsequences: false)
        {
            if let next = target[String(step)] { target = next }
            else if let index = Int(step), let next = target[index] { target = next }
            else { return nil }
        }
        return target
    }
}

extension ChatMessage
{
    //JSON goes in a code block, as Markdown would lose its lines and stars
    var shownText: String
    {
        guard isJSON != nil, let first = content.first(where: { !$0.isWhitespace }), first == "{" || first == "[" else { return content }
        return "```json\n" + content
    }

    var notJSONNote: String?
    {
        guard isJSON == false, error == nil, !content.isEmpty else { return nil }
        switch stats?.stopReason
        {
        case MessageStats.TOKEN_LIMIT, MessageStats.CONTEXT_FULL, MessageStats.STOPPED:
            return "The reply was cut short, so its JSON is not complete."
        default:
            return "This reply is not JSON. The engine has no way to hold this model to it."
        }
    }
}

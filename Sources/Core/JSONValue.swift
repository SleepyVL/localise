import Foundation

//Any JSON value, for tool arguments, MCP messages and mcp.json
enum JSONValue: Codable, Equatable
{
    case null
    case bool(Bool)
    case number(Double)
    case integer(Int64) //Whole numbers too big for a Double, such as 64-bit ids
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws
    {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int64.self)
        {
            //Small whole numbers stay as .number, so 7 and 7.0 are the same value
            self = value.magnitude <= UInt64(JSONValue.EXACT_LIMIT) ? .number(Double(value)) : .integer(value)
        }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else
        {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a JSON value")
        }
    }

    func encode(to encoder: Encoder) throws
    {
        var container = encoder.singleValueContainer()
        switch self
        {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value):
            //Written without a decimal point, so ids stay as 1 and not 1.0
            if value == value.rounded(), abs(value) < 9_007_199_254_740_992 { try container.encode(Int64(value)) }
            else { try container.encode(value) }
        case .integer(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    static let EXACT_LIMIT: Int64 = 9_007_199_254_740_992 //2^53

    static func parse(_ data: Data) -> JSONValue?
    {
        try? JSONDecoder().decode(JSONValue.self, from: data)
    }

    static func parse(_ text: String) -> JSONValue?
    {
        parse(Data(text.utf8))
    }

    //Keys are sorted so the same value always gives the same text
    func data(pretty: Bool = false) -> Data
    {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)) ?? Data("null".utf8)
    }

    func text(pretty: Bool = false) -> String
    {
        String(decoding: data(pretty: pretty), as: UTF8.self)
    }

    subscript(key: String) -> JSONValue?
    {
        if case .object(let object) = self { return object[key] }
        return nil
    }

    subscript(index: Int) -> JSONValue?
    {
        if case .array(let array) = self, index >= 0, index < array.count { return array[index] }
        return nil
    }

    var stringValue: String?
    {
        if case .string(let value) = self { return value }
        return nil
    }

    var doubleValue: Double?
    {
        if case .number(let value) = self { return value }
        if case .integer(let value) = self { return Double(value) }
        return nil
    }

    //Int() crashes on a Double that does not fit, so it is checked first
    var intValue: Int?
    {
        if case .integer(let value) = self { return Int(value) }
        if case .number(let value) = self, value.isFinite, abs(value) < 9.2e18 { return Int(value) }
        return nil
    }

    var boolValue: Bool?
    {
        if case .bool(let value) = self { return value }
        return nil
    }

    var arrayValue: [JSONValue]?
    {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]?
    {
        if case .object(let value) = self { return value }
        return nil
    }

    var isNull: Bool
    {
        if case .null = self { return true }
        return false
    }
}

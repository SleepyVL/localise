import Foundation
import CryptoKit

//The Model Context Protocol (MCP), which sends JSON-RPC 2.0 messages

struct JSONRPCError: Error, Equatable, LocalizedError
{
    var code: Int
    var message: String

    var errorDescription: String? { "\(message) (code \(code))" }
}

enum JSONRPCMessage: Equatable
{
    case response(id: Int, result: JSONValue)
    case failure(id: Int, error: JSONRPCError)
    case request(id: JSONValue, method: String, params: JSONValue?)
    case notification(method: String, params: JSONValue?)
}

enum JSONRPC
{
    static func request(id: Int, method: String, params: JSONValue? = nil) -> Data
    {
        var object: [String: JSONValue] = ["jsonrpc": .string("2.0"), "id": .number(Double(id)), "method": .string(method)]
        if let params { object["params"] = params }
        return JSONValue.object(object).data()
    }

    //A notification has no id, so nobody replies to it
    static func notification(method: String, params: JSONValue? = nil) -> Data
    {
        var object: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string(method)]
        if let params { object["params"] = params }
        return JSONValue.object(object).data()
    }

    static func result(id: JSONValue, result: JSONValue) -> Data
    {
        JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "result": result]).data()
    }

    static func error(id: JSONValue, code: Int, message: String) -> Data
    {
        let error = JSONValue.object(["code": .number(Double(code)), "message": .string(message)])
        return JSONValue.object(["jsonrpc": .string("2.0"), "id": id, "error": error]).data()
    }

    //Our ids are small whole numbers, so any other kind is not a reply to us
    static func replyID(_ value: JSONValue?) -> Int?
    {
        switch value
        {
        case .number(let number):
            guard number.isFinite, number == number.rounded(), number >= 0, number < 1e15 else { return nil }
            return Int(number)
        case .string(let text):
            guard text.count <= 15, !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(text)
        default:
            return nil
        }
    }

    static func decode(_ data: Data) -> JSONRPCMessage?
    {
        guard let json = JSONValue.parse(data) else { return nil }
        return decode(json)
    }

    static func decode(_ json: JSONValue) -> JSONRPCMessage?
    {
        guard json.objectValue != nil else { return nil }
        let id = json["id"]
        if let method = json["method"]?.stringValue
        {
            if let id, !id.isNull { return .request(id: id, method: method, params: json["params"]) }
            return .notification(method: method, params: json["params"])
        }
        guard let number = replyID(id) else { return nil }
        if let error = json["error"], !error.isNull
        {
            let rpcError = JSONRPCError(code: error["code"]?.intValue ?? 0, message: error["message"]?.stringValue ?? "Unknown error")
            return .failure(id: number, error: rpcError)
        }
        return .response(id: number, result: json["result"] ?? .null)
    }

    //A reply may be one message or an array of them
    static func decodeAll(_ data: Data) -> [JSONRPCMessage]
    {
        guard let json = JSONValue.parse(data) else { return [] }
        if let batch = json.arrayValue { return batch.compactMap { decode($0) } }
        return decode(json).map { [$0] } ?? []
    }
}

//Over stdio each message is one line of JSON
struct LineFramer
{
    private var buffer = Data()
    private var searched = 0 //So a long line is not searched again from the start

    //A server that never sends a line break would grow this for ever
    var pendingBytes: Int { buffer.count }

    mutating func feed(_ chunk: Data) -> [Data]
    {
        buffer.append(chunk)
        var lines: [Data] = []
        var start = 0
        buffer.withUnsafeBytes
        { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var from = searched
            while from < bytes.count, let hit = memchr(base + from, 0x0A, bytes.count - from)
            {
                let newline = base.distance(to: UnsafeRawPointer(hit))
                var end = newline
                if end > start, bytes[end - 1] == 0x0D { end -= 1 }
                if end > start { lines.append(Data(bytes: base + start, count: end - start)) }
                start = newline + 1
                from = start
            }
        }
        if start > 0 { buffer = Data(buffer.dropFirst(start)) }
        searched = buffer.count
        return lines
    }

    static func frame(_ message: Data) -> Data
    {
        var framed = message
        framed.append(0x0A)
        return framed
    }
}

//A SHA-256 print, so nobody can make different text with the same one
enum Fingerprint
{
    static func of(_ text: String) -> String
    {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func of(_ value: JSONValue) -> String
    {
        of(value.text()) //Keys are sorted, so the same value gives the same text
    }
}

struct MCPTool: Equatable, Identifiable
{
    var name: String
    var description: String
    var inputSchema: JSONValue

    var id: String { name }

    //Changes when the name, description or arguments change
    var fingerprint: String
    {
        Fingerprint.of(.object(["name": .string(name), "description": .string(description), "inputSchema": inputSchema]))
    }

    static func decodeList(_ result: JSONValue) -> [MCPTool]
    {
        var seen = Set<String>()
        return (result["tools"]?.arrayValue ?? []).compactMap
        { tool in
            //Two tools with the same name could not be told apart
            guard let name = tool["name"]?.stringValue, !name.isEmpty, seen.insert(name).inserted else { return nil }
            let empty = JSONValue.object(["type": .string("object"), "properties": .object([:])])
            let schema = tool["inputSchema"]?.objectValue != nil ? tool["inputSchema"]! : empty
            return MCPTool(name: name, description: tool["description"]?.stringValue ?? "", inputSchema: schema)
        }
    }
}

enum MCPResult
{
    //Pictures, sound and files come back as base64, so each becomes a short note
    static func text(from result: JSONValue) -> ToolOutcome
    {
        var pieces: [String] = []
        for item in result["content"]?.arrayValue ?? []
        {
            let type = item["type"]?.stringValue ?? ""
            switch type
            {
            case "text":
                pieces.append(item["text"]?.stringValue ?? "")
            case "image", "audio":
                pieces.append(note(kind: type, mime: item["mimeType"]?.stringValue, base64: item["data"]?.stringValue, name: nil))
            case "resource":
                let resource = item["resource"]
                if let text = resource?["text"]?.stringValue { pieces.append(text) }
                else
                {
                    pieces.append(note(kind: "file", mime: resource?["mimeType"]?.stringValue, base64: resource?["blob"]?.stringValue,
                                       name: resource?["uri"]?.stringValue))
                }
            case "resource_link":
                let name = item["name"]?.stringValue ?? item["title"]?.stringValue ?? "a resource"
                pieces.append("[Link to \(name): \(item["uri"]?.stringValue ?? "no address given")]")
            default:
                pieces.append("[The tool returned \(type.isEmpty ? "something" : "\"\(String(type.prefix(40)))\" content") that cannot be shown as text.]")
            }
        }
        //Some servers answer only with structured data
        if pieces.isEmpty, let structured = result["structuredContent"], !structured.isNull { pieces.append(structured.text()) }
        return ToolOutcome(text: pieces.joined(separator: "\n"), isError: result["isError"]?.boolValue ?? false)
    }

    private static func note(kind: String, mime: String?, base64: String?, name: String?) -> String
    {
        var parts: [String] = []
        if let name, !name.isEmpty { parts.append(String(name.prefix(200))) }
        if let mime, !mime.isEmpty { parts.append(String(mime.prefix(60))) }
        if let base64 { parts.append(ByteText.string(UInt64(base64.utf8.count / 4 * 3))) }
        let detail = parts.isEmpty ? "" : " (\(parts.joined(separator: ", ")))"
        let article = kind == "image" ? "an" : (kind == "audio" ? "" : "a")
        return "[The tool returned \(article.isEmpty ? "" : article + " ")\(kind)\(detail). It was not passed on because this model reads text only.]"
    }
}

//Kept as free-form JSON so settings the app does not know survive a save
struct MCPConfig: Equatable
{
    var root: JSONValue = .object(["mcpServers": .object([:])])

    static let EMPTY_TEXT = "{\n  \"mcpServers\": {}\n}\n"
    static let DEFAULT_TOOL_TIMEOUT: TimeInterval = 300

    struct Server: Equatable, Identifiable
    {
        var name: String
        var command: String?
        var args: [String]
        var env: [String: String]
        var url: String?
        var headers: [String: String]
        var disabled: Bool
        var disabledTools: [String] = []
        var cwd: String?
        var timeout: TimeInterval? //Seconds, nil for the usual five minutes

        var id: String { name }
        var isRemote: Bool { url != nil && (command ?? "").isEmpty }

        //Security: if any of this changes, the server restarts and old permissions stop counting
        var launchPrint: String
        {
            func pairs(_ map: [String: String]) -> JSONValue { .object(map.mapValues { .string($0) }) }
            return Fingerprint.of(.object([
                "command": .string(command ?? ""), "args": .array(args.map { .string($0) }), "env": pairs(env),
                "url": .string(url ?? ""), "headers": pairs(headers), "cwd": .string(cwd ?? "")
            ]))
        }

        func sameLaunch(as other: Server) -> Bool
        {
            name == other.name && command == other.command && args == other.args && env == other.env
                && url == other.url && headers == other.headers && cwd == other.cwd && timeout == other.timeout
        }
    }

    enum ConfigError: Error, LocalizedError, Equatable
    {
        case notJSON
        case missingServers
        case badServer(String)

        var errorDescription: String?
        {
            switch self
            {
            case .notJSON: return "This is not valid JSON."
            case .missingServers: return "The file needs a top-level \"mcpServers\" object."
            case .badServer(let name): return "Server \"\(name)\" needs either a \"command\" or a \"url\"."
            }
        }
    }

    //Different apps use different names for the list of servers
    private static let SERVER_KEYS = ["mcpServers", "servers", "context_servers"]

    private static func looksLikeServer(_ value: JSONValue) -> Bool
    {
        guard let entry = value.objectValue else { return false }
        return ["command", "url", "serverUrl", "httpUrl"].contains { entry[$0]?.stringValue?.isEmpty == false }
    }

    private static func normalise(_ value: JSONValue) -> JSONValue
    {
        guard var entry = value.objectValue else { return value }
        if entry["url"]?.stringValue?.isEmpty != false
        {
            for other in ["serverUrl", "httpUrl"]
            {
                if let address = entry[other]?.stringValue, !address.isEmpty
                {
                    entry["url"] = .string(address)
                    entry.removeValue(forKey: other)
                    break
                }
            }
        }
        if entry["enabled"]?.boolValue == false, entry["disabled"] == nil
        {
            entry["disabled"] = .bool(true)
            entry.removeValue(forKey: "enabled")
        }
        return .object(entry)
    }

    static func parse(_ text: String) throws -> MCPConfig
    {
        guard let json = JSONValue.parse(text), var top = json.objectValue else { throw ConfigError.notJSON }
        var servers: [String: JSONValue]
        if let own = top["mcpServers"]?.objectValue
        {
            servers = own
        }
        else if let key = SERVER_KEYS.first(where: { top[$0]?.objectValue != nil })
        {
            servers = top[key]!.objectValue!
            top.removeValue(forKey: key)
        }
        else if !top.isEmpty, top.values.allSatisfy({ looksLikeServer($0) })
        {
            servers = top
            top = [:]
        }
        else
        {
            throw ConfigError.missingServers
        }
        for (name, server) in servers
        {
            guard looksLikeServer(server) else { throw ConfigError.badServer(name) }
            servers[name] = normalise(server)
        }
        top["mcpServers"] = .object(servers)
        return MCPConfig(root: .object(top))
    }

    var text: String { root.text(pretty: true) + "\n" }

    private static func strings(_ value: JSONValue?) -> [String: String]
    {
        var result: [String: String] = [:]
        for (key, value) in value?.objectValue ?? [:] { result[key] = value.stringValue ?? value.text() }
        return result
    }

    var servers: [Server]
    {
        let entries = root["mcpServers"]?.objectValue ?? [:]
        return entries.keys.sorted().map
        { name in
            let entry = entries[name]!
            //A number such as a port is still an argument
            let args = (entry["args"]?.arrayValue ?? []).compactMap { $0.isNull ? nil : ($0.stringValue ?? $0.text()) }
            var timeout: TimeInterval?
            if let seconds = entry["timeout"]?.doubleValue, seconds.isFinite, seconds >= 1 { timeout = min(seconds, 86_400) }
            return Server(name: name, command: entry["command"]?.stringValue, args: args,
                          env: MCPConfig.strings(entry["env"]), url: entry["url"]?.stringValue,
                          headers: MCPConfig.strings(entry["headers"]),
                          disabled: entry["disabled"]?.boolValue ?? false,
                          disabledTools: (entry["disabledTools"]?.arrayValue ?? []).compactMap { $0.stringValue },
                          cwd: entry["cwd"]?.stringValue, timeout: timeout)
        }
    }

    private mutating func change(server name: String, _ edit: (inout [String: JSONValue]) -> Void)
    {
        guard var top = root.objectValue, var servers = top["mcpServers"]?.objectValue, var entry = servers[name]?.objectValue else { return }
        edit(&entry)
        servers[name] = .object(entry)
        top["mcpServers"] = .object(servers)
        root = .object(top)
    }

    mutating func setDisabled(_ disabled: Bool, server name: String)
    {
        change(server: name)
        { entry in
            if disabled { entry["disabled"] = .bool(true) } else { entry.removeValue(forKey: "disabled") }
        }
    }

    mutating func setTool(_ tool: String, enabled: Bool, server name: String)
    {
        change(server: name)
        { entry in
            var off = (entry["disabledTools"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { $0 != tool }
            if !enabled { off.append(tool) }
            if off.isEmpty { entry.removeValue(forKey: "disabledTools") } else { entry["disabledTools"] = .array(off.sorted().map { .string($0) }) }
        }
    }

    @discardableResult
    mutating func merge(_ other: MCPConfig) -> [String]
    {
        guard var top = root.objectValue else { return [] }
        var servers = top["mcpServers"]?.objectValue ?? [:]
        var added: [String] = []
        for (name, entry) in other.root["mcpServers"]?.objectValue ?? [:] where servers[name] == nil
        {
            servers[name] = entry
            added.append(name)
        }
        top["mcpServers"] = .object(servers)
        root = .object(top)
        return added.sorted()
    }

    //A file that cannot be read is copied first, or the next save would wipe it
    static func load(from file: URL = AppInfo.mcpFile) -> MCPConfig
    {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return MCPConfig() }
        if let config = try? parse(text) { return config }
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let aside = file.appendingPathExtension("broken")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.copyItem(at: file, to: aside)
        }
        return MCPConfig()
    }

    //Security: the file can hold keys, so it is never readable by anyone else, even for a moment
    func save(to file: URL = AppInfo.mcpFile) throws
    {
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString.prefix(8))")
        guard FileManager.default.createFile(atPath: temporary.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else
        {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(temporary.path, file.path) != 0
        {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}

//The chat API only takes letters, digits, "_" and "-", up to 64 characters
enum ToolNaming
{
    static let SEPARATOR = "__"
    static let LIMIT = 64

    static func safe(_ text: String) -> String
    {
        String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
    }

    //A short print is added when the name was changed, so two tools never share one
    static func modelName(server: String, tool: String) -> String
    {
        let plain = safe(server) + SEPARATOR + safe(tool)
        var readsBack = plain.count <= LIMIT && !server.isEmpty && !tool.isEmpty
        if readsBack, let cut = plain.range(of: SEPARATOR)
        {
            readsBack = plain[..<cut.lowerBound] == server && plain[cut.upperBound...] == tool
        }
        if readsBack { return plain }
        let print = Fingerprint.of(.array([.string(server), .string(tool)])).prefix(8)
        return String(plain.prefix(LIMIT - 9)) + "_" + print
    }

    //A server can copy another tool's name, so the later one gets a number
    static func assign(_ tools: [(server: String, tool: String)]) -> [String]
    {
        var taken = Set<String>()
        var names: [String] = []
        for pair in tools
        {
            let base = modelName(server: pair.server, tool: pair.tool)
            var name = base
            var counter = 2
            while !taken.insert(name).inserted
            {
                let suffix = "_\(counter)"
                name = String(base.prefix(LIMIT - suffix.count)) + suffix
                counter += 1
            }
            names.append(name)
        }
        return names
    }

    //Colons are escaped, so "a" + "b:c" and "a:b" + "c" stay different
    static func permissionKey(server: String, tool: String) -> String
    {
        func escape(_ text: String) -> String
        {
            text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ":", with: "\\:")
        }
        return "\(escape(server)):\(escape(tool))"
    }
}

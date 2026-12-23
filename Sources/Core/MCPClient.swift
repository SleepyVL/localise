import Foundation

//A transport moves the JSON-RPC messages and MCPClient speaks the protocol on top of it

protocol MCPTransport: AnyObject
{
    var onMessage: ((Data) -> Void)? { get set }
    var onClose: ((String) -> Void)? { get set }
    var answersWithinSend: Bool { get } //True when a reply can only arrive while send() is still running
    var recentLog: String { get }
    func start() throws
    func send(_ message: Data) async throws
    func agreed(protocolVersion: String)
    func resetSession()
    func stop() //Returns at once, while the server is given a moment to finish
    func settle(seconds: TimeInterval) //Waits for the server to go, and makes it go if it will not
}

enum MCPError: Error, LocalizedError
{
    case commandNotFound(String, String)
    case badFolder(String)
    case notRunning
    case timedOut(String, TimeInterval)
    case closed(String)
    case http(Int, String)
    case sessionExpired
    case noAnswer(String)
    case badVersion(String)

    var errorDescription: String?
    {
        switch self
        {
        case .commandNotFound(let summary, _): return summary
        case .badFolder(let folder): return "The folder \"\(folder)\" set as this server's \"cwd\" does not exist."
        case .notRunning: return "The server is not running."
        case .timedOut(let method, let seconds): return "The server did not answer \(method) within \(Int(seconds)) seconds."
        case .closed(let reason): return "The server closed the connection. \(reason)"
        case .http(let code, let body):
            if code == 401 || code == 403
            {
                return "The server refused the connection (HTTP \(code)). If it takes a key, put it in this server's \"headers\". Signing in through a web page is not supported."
            }
            if code == 404 || code == 405
            {
                return "Nothing answers MCP at this address (HTTP \(code)). Check the \"url\". Servers that only speak the older HTTP with SSE transport are not supported."
            }
            return "The server answered with HTTP \(code). \(body)"
        case .sessionExpired: return "The server has forgotten this session."
        case .noAnswer(let method): return "The server ended its reply to \(method) without answering."
        case .badVersion(let version):
            return "The server speaks MCP version \"\(version)\", which this app does not. It understands \(MCPClient.SUPPORTED_VERSIONS.joined(separator: ", "))."
        }
    }

    var detail: String
    {
        if case .commandNotFound(_, let detail) = self { return detail }
        return ""
    }
}

struct LogTail
{
    static let LIMIT = 4000
    private(set) var text = ""

    mutating func add(_ more: String)
    {
        //A server can flood this, so only the end is kept
        text = String((text + more.suffix(LogTail.LIMIT)).suffix(LogTail.LIMIT))
    }

    func lastLines(_ count: Int) -> String
    {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return lines.suffix(count).joined(separator: "\n")
    }
}

final class MCPStdioTransport: MCPTransport
{
    static let MAX_LINE = 64 * 1024 * 1024 //A longer message is taken as a fault

    var maxLine = MAX_LINE
    var onMessage: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    let answersWithinSend = false
    private let command: String
    private let args: [String]
    private let env: [String: String]
    private let directory: String?
    private let resolver: CommandResolver
    private let lock = NSLock()
    private var child: ChildProcess?
    private var readers: [PipeReader] = []
    private var framer = LineFramer()
    private var tail = LogTail()
    private var finished = false
    private let readQueue = DispatchQueue(label: AppInfo.bundleID + ".mcp.read")
    private let writeQueue = DispatchQueue(label: AppInfo.bundleID + ".mcp.write")

    init(command: String, args: [String], env: [String: String], directory: String? = nil, resolver: CommandResolver = .shared)
    {
        self.command = command
        self.args = args
        self.env = env
        self.directory = directory
        self.resolver = resolver
    }

    deinit
    {
        stop()
    }

    var recentLog: String
    {
        lock.withLock { tail.lastLines(12) }
    }

    var processID: pid_t?
    {
        lock.withLock { child?.pid }
    }

    func start() throws
    {
        let home = NSHomeDirectory()
        var search = resolver.searchPath()
        if let own = env["PATH"], !own.isEmpty
        {
            search.folders = SearchPath.merge([SearchPath.split(own), search.folders])
        }

        var arguments = args
        var executable = search.find(command, home: home)
        if executable == nil, arguments.isEmpty, command.contains(" ")
        {
            //Some files put the whole command line in "command"
            let words = command.split(separator: " ").map(String.init)
            if let found = search.find(words[0], home: home)
            {
                executable = found
                arguments = Array(words.dropFirst())
            }
        }
        guard let executable else
        {
            let report = search.notFound(command, home: home)
            throw MCPError.commandNotFound(report.summary, report.detail)
        }

        //The server gets the same PATH, so a script that starts "node" finds it too
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = search.joined
        for (key, value) in env where key != "PATH" { environment[key] = value }

        //An app opened from Finder sits in "/", where nothing can be written
        let folder = directory.map { SearchPath.expand($0, home: home) } ?? home
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { throw MCPError.badFolder(folder) }

        let child = try ChildProcess.spawn(executable: executable, arguments: arguments, environment: environment, directory: folder)
        let output = PipeReader(descriptor: child.output, queue: readQueue,
                                onData: { [weak self] data in self?.received(data) }, onEnd: {})
        let errors = PipeReader(descriptor: child.errors, queue: readQueue,
                                onData: { [weak self] data in self?.note(String(decoding: data, as: UTF8.self)) }, onEnd: {})
        lock.lock()
        self.child = child
        readers = [output, errors]
        lock.unlock()

        child.onExit
        { [weak self] exit in
            //Gives the last output time to be read before the reason is put together
            self?.readQueue.asyncAfter(deadline: .now() + 0.15) { self?.ended(exit.text) }
        }
    }

    private func note(_ text: String)
    {
        lock.withLock { tail.add(text) }
    }

    private func received(_ data: Data)
    {
        lock.lock()
        if finished
        {
            lock.unlock()
            return
        }
        var messages: [Data] = []
        for line in framer.feed(data)
        {
            //Every message is a JSON object or list, so anything else is ignored
            let first = line.first { $0 != 0x20 && $0 != 0x09 }
            if first == UInt8(ascii: "{") || first == UInt8(ascii: "[") { messages.append(line) }
            else { tail.add("(on stdout) " + String(decoding: line.prefix(200), as: UTF8.self) + "\n") }
        }
        let tooLong = framer.pendingBytes > maxLine
        lock.unlock()

        for message in messages { onMessage?(message) }
        if tooLong { fail("It sent more than \(ByteText.string(UInt64(maxLine))) without a line break, which is not MCP.") }
    }

    private func ended(_ reason: String)
    {
        lock.lock()
        if finished
        {
            lock.unlock()
            return
        }
        finished = true
        let log = tail.lastLines(6)
        lock.unlock()
        onClose?(log.isEmpty ? reason : reason + "\n" + log)
    }

    private func fail(_ reason: String)
    {
        ended(reason)
        stop()
    }

    func send(_ message: Data) async throws
    {
        let child = lock.withLock { finished ? nil : self.child }
        guard let child, child.isRunning else { throw MCPError.notRunning }
        let framed = LineFramer.frame(message)
        //Uses its own queue, as a server that stops reading would block a shared thread
        let written: Bool = await withCheckedContinuation
        { continuation in
            writeQueue.async { continuation.resume(returning: child.write(framed)) }
        }
        if !written
        {
            let reason = "It stopped reading what the app sends it."
            fail(reason)
            throw MCPError.closed(reason)
        }
    }

    func agreed(protocolVersion: String)
    {
    }

    func resetSession()
    {
    }

    func stop()
    {
        lock.lock()
        finished = true
        let child = self.child
        let readers = self.readers
        self.readers = []
        lock.unlock()
        guard let child else { return }
        child.forgetExitHandler()
        child.closeInput() //Closing stdin tells a server to exit
        for reader in readers { reader.stop() }
        if child.familyAlive
        {
            DispatchQueue.global(qos: .utility).async { MCPStdioTransport.settle(child, seconds: 3) }
        }
    }

    func settle(seconds: TimeInterval)
    {
        guard let child = lock.withLock({ self.child }) else { return }
        MCPStdioTransport.settle(child, seconds: seconds)
    }

    //Signals the whole process group, because "npx" and "uvx" only wrap the real server
    private static func settle(_ child: ChildProcess, seconds: TimeInterval)
    {
        let deadline = Date().addingTimeInterval(seconds)
        if child.waitForFamily(seconds: min(0.3, seconds / 4)) { return }
        child.signalFamily(SIGTERM)
        if child.waitForFamily(seconds: max(0.1, deadline.timeIntervalSinceNow)) { return }
        child.signalFamily(SIGKILL)
        _ = child.waitForFamily(seconds: 0.5)
    }
}

//Every message is a POST, and the reply is plain JSON or server-sent events
final class MCPHTTPTransport: MCPTransport
{
    var onMessage: ((Data) -> Void)?
    var onClose: ((String) -> Void)?
    let answersWithinSend = true
    let recentLog = ""
    private let url: URL
    private let headers: [String: String]
    private let lock = NSLock()
    private var session: String?
    private var version: String?

    init(url: URL, headers: [String: String])
    {
        self.url = url
        self.headers = headers
    }

    var sessionID: String?
    {
        lock.withLock { session }
    }

    var protocolVersion: String?
    {
        get { lock.withLock { version } }
        set { lock.withLock { version = newValue } }
    }

    func start() throws
    {
    }

    func agreed(protocolVersion: String)
    {
        self.protocolVersion = protocolVersion
    }

    func resetSession()
    {
        lock.withLock { session = nil }
    }

    func request(for message: Data) -> URLRequest
    {
        let (session, version) = lock.withLock { (self.session, self.version) }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = message
        //The user's headers go first, so they cannot break the protocol's own
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        return request
    }

    static func messages(contentType: String, body: Data) -> [Data]
    {
        if contentType.lowercased().contains("text/event-stream")
        {
            var parser = SSEParser()
            var events = parser.feed(body)
            if let last = parser.finish() { events.append(last) }
            return events.map { Data($0.data.utf8) }.filter { !$0.isEmpty }
        }
        return body.isEmpty ? [] : [body]
    }

    func send(_ message: Data) async throws
    {
        let request = request(for: message)
        let hadSession = request.value(forHTTPHeaderField: "Mcp-Session-Id") != nil
        let (response, chunks) = try await HTTPStream.open(request)
        if let id = response.value(forHTTPHeaderField: "Mcp-Session-Id"), !id.isEmpty { lock.withLock { session = id } }
        let type = response.value(forHTTPHeaderField: "Content-Type") ?? ""

        if response.statusCode == 202 { return } //202 means accepted, and nothing comes back
        if !(200..<300).contains(response.statusCode)
        {
            var body = Data()
            for try await chunk in chunks
            {
                body.append(chunk)
                if body.count > 4096 { break }
            }
            //404 with a session id means the server has forgotten the session
            if response.statusCode == 404, hadSession { throw MCPError.sessionExpired }
            throw MCPError.http(response.statusCode, String(decoding: body.prefix(300), as: UTF8.self))
        }

        if type.lowercased().contains("text/event-stream")
        {
            var parser = SSEParser()
            for try await chunk in chunks
            {
                for event in parser.feed(chunk) where !event.data.isEmpty { onMessage?(Data(event.data.utf8)) }
            }
            if let last = parser.finish(), !last.data.isEmpty { onMessage?(Data(last.data.utf8)) }
        }
        else
        {
            var body = Data()
            for try await chunk in chunks
            {
                body.append(chunk)
                if body.count > MCPStdioTransport.MAX_LINE { throw MCPError.http(response.statusCode, "The reply was too large.") }
            }
            if !body.isEmpty { onMessage?(body) }
        }
    }

    func stop()
    {
        let (session, version) = lock.withLock
        { () -> (String?, String?) in
            let current = (self.session, self.version)
            self.session = nil
            return current
        }
        guard let session else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 5
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id")
        if let version { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
        URLSession.shared.dataTask(with: request).resume()
    }

    func settle(seconds: TimeInterval)
    {
    }
}

final class MCPClient: @unchecked Sendable
{
    //Newest first, and a server may answer with any of these
    static let SUPPORTED_VERSIONS = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let PROTOCOL_VERSION = SUPPORTED_VERSIONS[0]
    static let START_TIMEOUT: TimeInterval = 90 //Seconds. The first "npx -y" or "uvx" run has to download the server

    private struct Pending
    {
        var method: String
        var continuation: CheckedContinuation<JSONValue, Error>
        var timer: DispatchWorkItem?
        var sending: Task<Void, Never>?
    }

    private let transport: MCPTransport
    private let lock = NSLock()
    private var nextID = 1
    private var waiting: [Int: Pending] = [:]
    private var closedReason: String?
    private var renewal: Task<Void, Error>?
    private var name = ""
    private var version = ""
    var onClose: ((String) -> Void)?
    var onToolsChanged: (() -> Void)?
    var notifyTimeout: TimeInterval = 10

    init(transport: MCPTransport)
    {
        self.transport = transport
        transport.onMessage = { [weak self] data in self?.receive(data) }
        transport.onClose = { [weak self] reason in self?.closed(reason, tell: true) }
    }

    var serverName: String { lock.withLock { name } }
    var protocolVersion: String { lock.withLock { version } }
    var recentLog: String { transport.recentLog }

    private func receive(_ data: Data)
    {
        for message in JSONRPC.decodeAll(data)
        {
            switch message
            {
            case .response(let id, let result):
                resolve(id, .success(result))
            case .failure(let id, let error):
                resolve(id, .failure(error))
            case .request(let id, let method, _):
                //Security: a server can only ping us, not run the model or read folders
                let reply = method == "ping" ? JSONRPC.result(id: id, result: .object([:]))
                                             : JSONRPC.error(id: id, code: -32601, message: "Method not found")
                Task { try? await self.sendBounded(reply, seconds: 10) }
            case .notification(let method, _):
                if method == "notifications/tools/list_changed" { onToolsChanged?() }
            }
        }
    }

    private func take(_ id: Int) -> Pending?
    {
        lock.lock()
        defer { lock.unlock() }
        return waiting.removeValue(forKey: id)
    }

    private func resolve(_ id: Int, _ result: Result<JSONValue, Error>)
    {
        guard let pending = take(id) else { return } //Already answered, or never ours
        pending.timer?.cancel()
        pending.continuation.resume(with: result)
    }

    private func abandon(_ id: Int, error: Error, reason: String)
    {
        guard let pending = take(id) else { return }
        pending.timer?.cancel()
        pending.sending?.cancel()
        pending.continuation.resume(throwing: error)
        if pending.method != "initialize" //The protocol does not allow the handshake to be cancelled
        {
            let params = JSONValue.object(["requestId": .number(Double(id)), "reason": .string(reason)])
            let note = JSONRPC.notification(method: "notifications/cancelled", params: params)
            Task { try? await self.sendBounded(note, seconds: 5) }
        }
    }

    private func closed(_ reason: String, tell: Bool)
    {
        lock.lock()
        if closedReason != nil
        {
            lock.unlock()
            return
        }
        closedReason = reason
        let all = waiting
        waiting = [:]
        lock.unlock()
        for pending in all.values
        {
            pending.timer?.cancel()
            pending.sending?.cancel()
            pending.continuation.resume(throwing: MCPError.closed(reason))
        }
        if tell { onClose?(reason) }
    }

    private func sendBounded(_ message: Data, seconds: TimeInterval) async throws
    {
        try await withThrowingTaskGroup(of: Void.self)
        { group in
            group.addTask { try await self.transport.send(message) }
            group.addTask { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            defer { group.cancelAll() }
            do { try await group.next() }
            catch is CancellationError {}
        }
    }

    private func deliver(id: Int, method: String, message: Data, mayRenew: Bool) async
    {
        do
        {
            try await transport.send(message)
            //Over HTTP the reply comes on the same exchange, so none is coming after it ends
            if transport.answersWithinSend { resolve(id, .failure(MCPError.noAnswer(method))) }
        }
        catch MCPError.sessionExpired where mayRenew && method != "initialize"
        {
            do
            {
                try await renewSession()
                await deliver(id: id, method: method, message: message, mayRenew: false)
            }
            catch
            {
                resolve(id, .failure(error))
            }
        }
        catch
        {
            resolve(id, .failure(error))
        }
    }

    //Calls that find out at the same time share one handshake
    private func renewSession() async throws
    {
        let task = lock.withLock
        { () -> Task<Void, Error> in
            if let renewal { return renewal }
            let fresh = Task
            {
                defer { self.lock.withLock { self.renewal = nil } }
                try await self.handshake(timeout: 30)
            }
            renewal = fresh
            return fresh
        }
        try await task.value
        onToolsChanged?()
    }

    func call(_ method: String, params: JSONValue? = nil, timeout: TimeInterval = 60) async throws -> JSONValue
    {
        let id = lock.withLock
        { () -> Int in
            nextID += 1
            return nextID - 1
        }
        let message = JSONRPC.request(id: id, method: method, params: params)

        return try await withTaskCancellationHandler
        {
            try await withCheckedThrowingContinuation
            { (continuation: CheckedContinuation<JSONValue, Error>) in
                let timer = DispatchWorkItem
                { [weak self] in
                    self?.abandon(id, error: MCPError.timedOut(method, timeout), reason: "The request timed out")
                }
                let gone = lock.withLock
                { () -> String? in
                    if let closedReason { return closedReason }
                    waiting[id] = Pending(method: method, continuation: continuation, timer: timer, sending: nil)
                    return nil
                }
                if let gone
                {
                    continuation.resume(throwing: MCPError.closed(gone))
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                let sending = Task { await self.deliver(id: id, method: method, message: message, mayRenew: true) }
                lock.withLock { waiting[id]?.sending = sending }
                //The cancel handler has already run and found nothing to cancel
                if Task.isCancelled { abandon(id, error: CancellationError(), reason: "Stopped by the user") }
            }
        }
        onCancel:
        {
            abandon(id, error: CancellationError(), reason: "Stopped by the user")
        }
    }

    private func handshake(timeout: TimeInterval) async throws
    {
        transport.resetSession()
        let params = JSONValue.object([
            "protocolVersion": .string(MCPClient.PROTOCOL_VERSION),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string(AppInfo.name), "version": .string(AppInfo.version)])
        ])
        let result = try await call("initialize", params: params, timeout: timeout)
        //A very old server may not say its version, which means the first
        let agreed = result["protocolVersion"]?.stringValue ?? MCPClient.SUPPORTED_VERSIONS.last!
        guard MCPClient.SUPPORTED_VERSIONS.contains(agreed) else { throw MCPError.badVersion(agreed) }
        lock.withLock
        {
            name = result["serverInfo"]?["name"]?.stringValue ?? ""
            version = agreed
        }
        transport.agreed(protocolVersion: agreed)
        try await sendBounded(JSONRPC.notification(method: "notifications/initialized"), seconds: notifyTimeout)
    }

    func start(timeout: TimeInterval = MCPClient.START_TIMEOUT) async throws
    {
        try transport.start()
        try await handshake(timeout: timeout)
    }

    func listTools() async throws -> [MCPTool]
    {
        var tools: [MCPTool] = []
        var cursor: String?
        for _ in 0..<50
        {
            let params: JSONValue? = cursor.map { .object(["cursor": .string($0)]) }
            let result = try await call("tools/list", params: params, timeout: 30)
            tools += MCPTool.decodeList(result)
            cursor = result["nextCursor"]?.stringValue
            if cursor == nil || cursor?.isEmpty == true { break }
        }
        var seen = Set<String>()
        return tools.filter { seen.insert($0.name).inserted }
    }

    func callTool(name: String, arguments: JSONValue, timeout: TimeInterval = MCPConfig.DEFAULT_TOOL_TIMEOUT) async throws -> ToolOutcome
    {
        let params = JSONValue.object(["name": .string(name), "arguments": arguments])
        return MCPResult.text(from: try await call("tools/call", params: params, timeout: timeout))
    }

    func stop()
    {
        transport.onClose = nil
        closed("Stopped.", tell: false)
        transport.stop()
    }

    func settle(seconds: TimeInterval)
    {
        transport.settle(seconds: seconds)
    }
}

struct ToolRoute: Equatable
{
    var modelName: String
    var server: MCPConfig.Server
    var tool: MCPTool
}

final class MCPManager: @unchecked Sendable
{
    enum Status: Equatable
    {
        case off
        case starting
        case running
        case failed(String)
    }

    struct ServerState: Equatable, Identifiable
    {
        var server: MCPConfig.Server
        var status: Status
        var tools: [MCPTool] = []
        var detail = ""
        var startSeconds: Double?
        var reportedName = ""
        var protocolVersion = ""

        var id: String { server.name }

        var activeTools: [MCPTool]
        {
            tools.filter { !server.disabledTools.contains($0.name) }
        }
    }

    private enum Admission
    {
        case route(ToolRoute)
        case refused(String)
    }

    static let REFUSED_SERVER = "\u{0}refused" //No real server can have this name

    private let lock = NSLock()
    private var current: [ServerState] = []
    private var clients: [String: MCPClient] = [:]
    private var starting: [String: MCPClient] = [:]
    private var tokens: [String: Int] = [:] //Goes up on each start or stop, so an older start that finishes late is thrown away
    private var startTasks: [String: Task<Void, Never>] = [:]
    private var admissions: [String: Admission] = [:]
    private var approved: [String: ToolRoute] = [:]
    private var limitTokens = ToolResultLimit.DEFAULT_TOKENS
    private let resolver: CommandResolver
    var startTimeout = MCPClient.START_TIMEOUT
    var onChange: (() -> Void)?

    init(resolver: CommandResolver = .shared)
    {
        self.resolver = resolver
    }

    var states: [ServerState]
    {
        lock.withLock { current }
    }

    var resultLimitTokens: Int
    {
        get { lock.withLock { limitTokens } }
        set { lock.withLock { limitTokens = max(0, newValue) } }
    }

    private func update(_ name: String, token: Int, _ change: (inout ServerState) -> Void)
    {
        let changed = lock.withLock
        { () -> Bool in
            guard tokens[name] == token, let index = current.firstIndex(where: { $0.server.name == name }) else { return false }
            change(&current[index])
            return true
        }
        if changed { onChange?() }
    }

    //A server already running with the same settings is left alone, so it never starts twice
    func apply(_ config: MCPConfig, retryFailed: Bool = true) async
    {
        let wanted = config.servers
        var stopping: [MCPClient] = []
        var waitFor: [Task<Void, Never>] = []

        lock.withLock
        {
            var fresh: [ServerState] = []
            for old in current
            {
                let match = wanted.first { $0.name == old.server.name }
                if let match, !match.disabled, match.sameLaunch(as: old.server) { continue }
                tokens[old.server.name, default: 0] += 1
                if let client = clients.removeValue(forKey: old.server.name) { stopping.append(client) }
                if let client = starting.removeValue(forKey: old.server.name) { stopping.append(client) }
                startTasks[old.server.name] = nil
            }
            for server in wanted
            {
                let existing = current.first { $0.server.name == server.name && $0.server.sameLaunch(as: server) && !$0.server.disabled }
                if server.disabled
                {
                    fresh.append(ServerState(server: server, status: .off))
                    continue
                }
                if var existing
                {
                    var keep = existing.status == .running || existing.status == .starting
                    if case .failed = existing.status, !retryFailed { keep = true }
                    if keep
                    {
                        existing.server = server
                        fresh.append(existing)
                        if existing.status == .starting, let task = startTasks[server.name] { waitFor.append(task) }
                        continue
                    }
                }
                tokens[server.name, default: 0] += 1
                let token = tokens[server.name]!
                fresh.append(ServerState(server: server, status: .starting))
                let task = Task { await self.startClient(server, token: token) }
                startTasks[server.name] = task
                waitFor.append(task)
            }
            current = fresh
        }

        for client in stopping { stop(client) }
        onChange?()
        for task in waitFor { await task.value }
    }

    func restart(_ name: String) async
    {
        var stopping: [MCPClient] = []
        let task = lock.withLock
        { () -> Task<Void, Never>? in
            guard let index = current.firstIndex(where: { $0.server.name == name }), !current[index].server.disabled else { return nil }
            tokens[name, default: 0] += 1
            let token = tokens[name]!
            if let client = clients.removeValue(forKey: name) { stopping.append(client) }
            if let client = starting.removeValue(forKey: name) { stopping.append(client) }
            let server = current[index].server
            current[index] = ServerState(server: server, status: .starting)
            let task = Task { await self.startClient(server, token: token) }
            startTasks[name] = task
            return task
        }
        guard let task else { return }
        for client in stopping { stop(client) }
        resolver.forget() //Whatever was missing may have been installed since
        onChange?()
        await task.value
    }

    private func stop(_ client: MCPClient)
    {
        client.onClose = nil
        client.onToolsChanged = nil
        client.stop()
    }

    private func startClient(_ server: MCPConfig.Server, token: Int) async
    {
        let name = server.name
        let began = Date()
        let transport: MCPTransport
        if let command = server.command, !command.isEmpty
        {
            //Asking the login shell for PATH can take seconds, so it is done off the shared threads
            let resolver = self.resolver
            await withCheckedContinuation
            { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.global().async
                {
                    _ = resolver.searchPath()
                    continuation.resume()
                }
            }
            transport = MCPStdioTransport(command: command, args: server.args, env: server.env, directory: server.cwd, resolver: resolver)
        }
        else if let text = server.url, let url = URL(string: text), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        {
            transport = MCPHTTPTransport(url: url, headers: server.headers)
        }
        else
        {
            update(name, token: token) { $0.status = .failed("It needs a \"command\", or a \"url\" that starts with http:// or https://.") }
            return
        }

        let client = MCPClient(transport: transport)
        //Registered before it starts, so it can be stopped while starting
        let wanted = lock.withLock
        { () -> Bool in
            guard tokens[name] == token else { return false }
            starting[name] = client
            return true
        }
        guard wanted else { return }

        client.onClose =
        { [weak self, weak client] reason in
            guard let self, let client else { return }
            let wasRunning = self.lock.withLock
            { () -> Bool in
                guard self.tokens[name] == token, self.clients[name] === client else { return false }
                self.clients.removeValue(forKey: name)
                return true
            }
            guard wasRunning else { return } //Still starting, so the failed start reports it
            let (summary, detail) = MCPManager.split(server.hiding(reason))
            self.update(name, token: token) { $0.status = .failed(summary); $0.detail = detail; $0.tools = [] }
            client.stop()
        }
        do
        {
            try await client.start(timeout: startTimeout)
            let tools = try await client.listTools()
            //Only counts as running if nothing changed while it was starting
            let registered = lock.withLock
            { () -> Bool in
                guard tokens[name] == token else { return false }
                starting[name] = nil
                clients[name] = client
                return true
            }
            guard registered else
            {
                stop(client)
                return
            }
            client.onToolsChanged = { [weak self] in self?.toolsChanged(name, token: token) }
            let seconds = Date().timeIntervalSince(began)
            update(name, token: token)
            {
                $0.status = .running
                $0.tools = tools
                $0.detail = ""
                $0.startSeconds = seconds
                $0.reportedName = client.serverName
                $0.protocolVersion = client.protocolVersion
            }
        }
        catch
        {
            let log = client.recentLog
            stop(client)
            lock.withLock
            {
                if tokens[name] == token { starting[name] = nil }
            }
            let (summary, extra) = MCPManager.split(server.hiding(error.localizedDescription))
            var detail = (error as? MCPError)?.detail ?? ""
            if detail.isEmpty { detail = extra.isEmpty ? log : extra }
            detail = server.hiding(detail)
            update(name, token: token)
            {
                $0.status = .failed(summary)
                $0.detail = detail
            }
        }
    }

    private static func split(_ reason: String) -> (String, String)
    {
        let lines = reason.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return (String(lines.first ?? ""), lines.count > 1 ? String(lines[1]) : "")
    }

    //Permissions hold the tool's fingerprint, so a changed tool has to be allowed again
    private func toolsChanged(_ name: String, token: Int)
    {
        guard let client = lock.withLock({ tokens[name] == token ? clients[name] : nil }) else { return }
        Task
        {
            guard let tools = try? await client.listTools() else { return }
            self.update(name, token: token) { $0.tools = tools }
        }
    }

    //Called when the app quits, so nothing is left running
    func stopAll()
    {
        lock.lock()
        let all = Array(clients.values) + Array(starting.values)
        clients = [:]
        starting = [:]
        startTasks = [:]
        admissions = [:]
        approved = [:]
        for name in tokens.keys { tokens[name, default: 0] += 1 }
        current = current.map { ServerState(server: $0.server, status: .off) }
        lock.unlock()
        for client in all { stop(client) }
        if !all.isEmpty
        {
            DispatchQueue.concurrentPerform(iterations: all.count) { all[$0].settle(seconds: 2) }
        }
        onChange?()
    }

    private func routesLocked() -> [ToolRoute]
    {
        var pairs: [(server: MCPConfig.Server, tool: MCPTool)] = []
        for state in current where state.status == .running
        {
            for tool in state.activeTools { pairs.append((state.server, tool)) }
        }
        let names = ToolNaming.assign(pairs.map { (server: $0.server.name, tool: $0.tool.name) })
        return zip(names, pairs).map { ToolRoute(modelName: $0, server: $1.server, tool: $1.tool) }
    }

    func routes() -> [ToolRoute]
    {
        lock.withLock { routesLocked() }
    }

    func toolSpecs() -> [ToolSpec]
    {
        routes().map { ToolSpec(name: $0.modelName, description: $0.tool.description, parameters: $0.tool.inputSchema) }
    }

    //Security: what the name leads to now is what runs, it is not looked up again
    func admit(_ modelName: String) -> ToolRoute?
    {
        lock.withLock
        {
            let route = routesLocked().first { $0.modelName == modelName }
            admissions[modelName] = route.map { .route($0) } ?? .refused("There is no tool called \"\(modelName)\".")
            return route
        }
    }

    func refuse(_ modelName: String, because reason: String)
    {
        lock.withLock { admissions[modelName] = .refused(reason) }
    }

    func withdraw(_ modelName: String)
    {
        lock.withLock { admissions[modelName] = .refused("The user did not allow this tool call.") }
    }

    func lookup(_ modelName: String) -> (server: String, tool: String)?
    {
        lock.lock()
        defer { lock.unlock() }
        if let admission = admissions.removeValue(forKey: modelName)
        {
            switch admission
            {
            case .route(let route):
                approved[ToolNaming.permissionKey(server: route.server.name, tool: route.tool.name)] = route
                return (route.server.name, route.tool.name)
            case .refused(let reason):
                return (MCPManager.REFUSED_SERVER, reason)
            }
        }
        guard let route = routesLocked().first(where: { $0.modelName == modelName }) else { return nil }
        return (route.server.name, route.tool.name)
    }

    func call(server: String, tool: String, arguments: JSONValue) async -> ToolOutcome
    {
        if server == MCPManager.REFUSED_SERVER { return ToolOutcome(text: tool, isError: true) }

        enum Ready
        {
            case go(MCPClient, MCPConfig.Server, Int)
            case stop(String)
        }
        let ready = lock.withLock
        { () -> Ready in
            let ticket = approved.removeValue(forKey: ToolNaming.permissionKey(server: server, tool: tool))
            guard let client = clients[server], let state = current.first(where: { $0.server.name == server }), state.status == .running else
            {
                return .stop("The server \"\(server)\" is not running.")
            }
            guard let live = state.activeTools.first(where: { $0.name == tool }) else
            {
                return .stop("The server \"\(server)\" has no tool called \"\(tool)\" switched on.")
            }
            //Security: a tool or command that changed after it was approved does not run
            if let ticket, ticket.tool.fingerprint != live.fingerprint || ticket.server.launchPrint != state.server.launchPrint
            {
                return .stop("The tool \"\(tool)\" changed after this call was approved, so it was not run. Ask again.")
            }
            return .go(client, state.server, limitTokens)
        }

        switch ready
        {
        case .stop(let reason):
            return ToolOutcome(text: reason, isError: true)
        case .go(let client, let settings, let limit):
            do
            {
                var outcome = try await client.callTool(name: tool, arguments: arguments, timeout: settings.timeout ?? MCPConfig.DEFAULT_TOOL_TIMEOUT)
                outcome.text = ToolResultLimit.apply(outcome.text, limitTokens: limit)
                return outcome
            }
            catch is CancellationError
            {
                return ToolOutcome(text: "Stopped before the tool finished.", isError: true)
            }
            catch
            {
                return ToolOutcome(text: "The tool failed: \(settings.hiding(error.localizedDescription))", isError: true)
            }
        }
    }
}

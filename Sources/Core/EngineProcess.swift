import Foundation
import Darwin

enum EngineError: Error, LocalizedError, Equatable
{
    case noEngine
    case launchFailed(String)
    case exitedEarly(code: Int32, log: String)
    case timedOut
    case stopped(reason: String, log: String)
    case portInUse(Int)
    case wrongServer(port: Int) //Something answers on the port, but not our engine

    var errorDescription: String?
    {
        switch self
        {
        case .noEngine: return "No engine for this Mac was found."
        case .launchFailed(let reason): return "The engine could not be started: \(reason)"
        case .exitedEarly(let code, let log): return "The engine stopped while loading (exit code \(code)).\n\(log)"
        case .timedOut: return "The engine took too long to load the model."
        case .stopped(let reason, _): return reason
        case .portInUse(let port): return "Port \(port) is already in use by another program. Choose a different port in Settings, under For developers, or close the other program."
        case .wrongServer(let port): return "Another program is answering on port \(port), so the engine could not use it. Choose a different port in Settings, under For developers."
        }
    }

    var log: String
    {
        switch self
        {
        case .exitedEarly(_, let log), .stopped(_, let log): return log
        default: return ""
        }
    }
}

struct EngineProps: Equatable
{
    var contextLength = 0
    var modelPath = ""
    var slots = 0
    var chatTemplate = ""
    var seesPictures: Bool? //nil when the build does not say

    static func decode(_ data: Data) -> EngineProps?
    {
        guard let json = JSONValue.parse(data) else { return nil }
        var props = EngineProps()
        props.contextLength = json["default_generation_settings"]?["n_ctx"]?.intValue ?? 0
        props.modelPath = json["model_path"]?.stringValue ?? ""
        props.slots = json["total_slots"]?.intValue ?? 0
        props.chatTemplate = json["chat_template"]?.stringValue ?? ""
        props.seesPictures = json["modalities"]?["vision"]?.boolValue
        return props
    }
}

//These are the engine's own figures, not the app's estimate
struct EngineLogReport: Equatable
{
    enum Phase: Int, Comparable
    {
        case starting, opening, readingWeights, preparingContext, warmingUp, ready

        static func < (left: Phase, right: Phase) -> Bool { left.rawValue < right.rawValue }

        var label: String
        {
            switch self
            {
            case .starting: return "Starting the engine"
            case .opening: return "Opening the model"
            case .readingWeights: return "Reading the weights"
            case .preparingContext: return "Setting up the context"
            case .warmingUp: return "Warming up"
            case .ready: return "Ready"
            }
        }
    }

    var phase: Phase = .starting
    var layersOnCard: Int?
    var totalLayers: Int?
    var buffers: [String: UInt64] = [:]
    var flashAttention: Bool?
    var draftingRefused = false //The model's draft layers cannot be used
    var draftingMissing = false //They could not be started, for whatever reason
    var problems: [String] = []
    var pictureFileBytes: UInt64 = 0
    private var contexts = 0
    private var sharesCompute = false //The latest context works in the first one's buffer

    static func onProcessor(_ device: String) -> Bool
    {
        let name = device.uppercased()
        return name.hasPrefix("CPU") || name == "HOST"
    }

    var cardBytes: UInt64 { buffers.filter { !EngineLogReport.onProcessor($0.key) }.values.reduce(0, +) }
    var hostBytes: UInt64 { buffers.filter { EngineLogReport.onProcessor($0.key) }.values.reduce(0, +) }
    var hasMemoryFigures: Bool { !buffers.isEmpty }

    mutating func read(_ line: String)
    {
        if line.contains("load_model: loading model") || line.contains("llama_model_loader: loaded meta data") { advance(.opening) }
        else if line.contains("loading model tensors") { advance(.readingWeights) }
        else if line.contains("llama_context: constructing") || line.contains("llama_init_from_model") || line.contains("llama_new_context_with_model") { advance(.preparingContext) }
        else if line.contains("warming up the model") { advance(.warmingUp) }
        else if line.contains("model loaded") || line.contains("server is listening") { advance(.ready) }
        if line.contains("llama_context: constructing")
        {
            contexts += 1
            sharesCompute = false
        }
        else if line.contains("sharing the compute buffers of the parent context") { sharesCompute = true }
        else if line.contains("drafting: off") { draftingRefused = true }
        else if line.contains("no drafting, the model runs") { draftingMissing = true }

        if let range = line.range(of: "offloaded "), line.contains("layers to GPU")
        {
            let numbers = line[range.upperBound...].prefix { $0.isNumber || $0 == "/" }.split(separator: "/")
            if numbers.count == 2, let on = Int(numbers[0]), let total = Int(numbers[1])
            {
                layersOnCard = on
                totalLayers = total
            }
        }
        if let range = line.range(of: " buffer size")
        {
            //"MTL0_Mapped model buffer size = 1050.43 MiB"
            let before = line[..<range.lowerBound].split(separator: " ")
            let after = line[range.upperBound...].split(whereSeparator: { $0 == " " || $0 == "=" })
            if before.count >= 2, let amount = after.first.flatMap({ Double($0) }), amount >= 0, amount < 1e9
            {
                let device = String(before[before.count - 2]).replacingOccurrences(of: "_Mapped", with: "").replacingOccurrences(of: "_Private", with: "")
                let kind = String(before[before.count - 1])
                let bytes = UInt64(amount * 1024 * 1024)
                if ["mtmd_", "clip_", "alloc_compute_meta:", "reserve_compute_meta:"].contains(where: { line.contains($0) })
                {
                    if !buffers.keys.contains(where: { $0.hasSuffix(" picture reader") }) { buffers[device + " picture reader"] = pictureFileBytes }
                    buffers[device + " pictures"] = bytes
                    return
                }
                switch kind
                {
                case "model", "KV", "RS": buffers[device + " " + kind, default: 0] += bytes
                //The engine repeats this size each time it checks, so replace it and do not add
                case "compute": buffers[device + " " + kind + (sharesCompute || contexts < 2 ? "" : " \(contexts)")] = bytes
                case "h_nextn": buffers[device + " " + kind] = bytes
                default: break
                }
            }
        }
        //"tier_init: 40 of 40 layers have slots on the card, 53 in the first, 3978 MiB"
        if line.contains("tier_init:"), line.contains("have slots on the card"), line.hasSuffix(" MiB"),
           let amount = line.dropLast(4).split(separator: " ").last.flatMap({ Double($0) }), amount >= 0, amount < 1e9
        {
            buffers["card tier"] = UInt64(amount * 1024 * 1024)
        }
        //Newer builds say "Flash Attention enabled", older ones "flash_attn    = disabled"
        let squeezed = line.split(separator: " ").joined(separator: " ")
        if squeezed.contains("Flash Attention enabled") || squeezed.contains("flash_attn = enabled") { flashAttention = true }
        else if squeezed.contains("Flash Attention disabled") || squeezed.contains("flash_attn = disabled") || squeezed.contains("flash_attn = off") { flashAttention = false }

        let lowered = line.lowercased()
        let looksBad = line.contains(" E ") || lowered.contains("error") || lowered.contains("failed") || lowered.contains("unable to")
            || lowered.contains("couldn't") || lowered.contains("cannot") || lowered.contains("invalid") || lowered.contains("out of memory")
        if looksBad, !lowered.contains("logit bias"), !lowered.contains("cors")
        {
            problems.append(line)
            if problems.count > 12 { problems.removeFirst(problems.count - 12) }
        }
    }

    private mutating func advance(_ next: Phase)
    {
        if next > phase { phase = next }
    }
}

enum EngineFailure
{
    static let MEMORY_WORDS = ["out of memory", "outofdevicememory", "out_of_device_memory", "failed to allocate", "unable to allocate", "insufficient memory",
                               "bad_alloc", "failed to create context", "failed to initialize the context", "cannot allocate"]
    static let DRIVER_WORDS = ["compute pipeline", "mvk-error", "vk::", "vulkan error", "gpu timeout", "command buffer"]

    //What another way of running could get round, nil for anything else
    static func kind(log: String, killed: Bool = false) -> PastRun.Failure?
    {
        let text = log.lowercased()
        if killed || MEMORY_WORDS.contains(where: { text.contains($0) }) { return .memory }
        return DRIVER_WORDS.contains { text.contains($0) } ? .graphics : nil
    }

    //The engine names the kind it does not know in quotes
    private static func unknownKind(_ log: String) -> String?
    {
        guard let start = log.range(of: "unknown model architecture: '"), let end = log[start.upperBound...].firstIndex(of: "'") else { return nil }
        let name = String(log[start.upperBound..<end])
        return name.isEmpty || name.count > 40 ? nil : name
    }

    static func cause(log: String) -> String?
    {
        let text = log.lowercased()
        func has(_ words: String...) -> Bool { has(words) }
        func has(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        if has("couldn't bind", "address already in use", "bind failed", "failed to bind")
        {
            return "The port it was told to listen on is already in use by another program."
        }
        if has(MEMORY_WORDS)
        {
            return "It ran out of memory. Try a smaller context length or fewer layers on the graphics card."
        }
        if has(DRIVER_WORDS)
        {
            return "The graphics card could not run this model: its driver gave an error. The model may still run on the processor, with the layers on the graphics card set to 0."
        }
        if has("invalid magic", "not within the file bounds", "not within file bounds", "failed to read magic", "unexpectedly reached end of file",
               "failed to read tensor", "invalid split", "corrupted", "read error", "bad gguf")
        {
            return "The model file is damaged or incomplete. Download it again."
        }
        if has("failed to load split", "split file", "no such file or directory")
        {
            return "Part of the model is missing from its folder. Download it again."
        }
        if has("invalid argument", "unknown argument", "error while handling argument")
        {
            return "This engine does not understand one of the settings it was started with."
        }
        if has("unknown model architecture", "unknown architecture", "unsupported model architecture")
        {
            let name = unknownKind(log).map { " (\($0))" } ?? ""
            return "The engine does not know this kind of model\(name) yet, so no setting will help. A newer version of Localise may run it. Until then, choose another model."
        }
        if has("missing tensor", "wrong number of tensors", "has wrong shape", "key not found in model", "unknown pre-tokenizer type")
        {
            return "The engine knows this kind of model, but not a file laid out like this one. It was probably made for an older or newer engine, so look for a more recent file of the same model."
        }
        if has("library not loaded", "image not found", "symbol not found", "dyld")
        {
            return "A library the engine needs is missing or does not match it, so the engine's folder is incomplete."
        }
        if has("failed to load model", "error loading model", "unable to load model")
        {
            return "It could not read the model file."
        }
        return nil
    }

    static func lastComplaint(log: String) -> String?
    {
        for line in log.split(separator: "\n").reversed()
        {
            let lowered = line.lowercased()
            guard lowered.contains("error") || lowered.contains("failed") || lowered.contains("fatal") || lowered.contains("abort")
                  || lowered.contains("exception") || lowered.contains("unable to") || lowered.contains("cannot ") else { continue }
            var words = line.split(separator: " ", omittingEmptySubsequences: true)
            while let first = words.first, first.count <= 1 || first.allSatisfy({ $0.isNumber || $0 == "." })
            {
                words.removeFirst()
            }
            let text = words.joined(separator: " ")
            if text.isEmpty { continue }
            return text.count > 240 ? String(text.prefix(240)) + "…" : text
        }
        return nil
    }

    static func describe(reason: Process.TerminationReason, status: Int32, whileLoading: Bool, log: String) -> String
    {
        var text: String
        if reason == .uncaughtSignal
        {
            switch status
            {
            case SIGKILL: text = "The engine was killed (signal 9), either by another program or by macOS running short of memory."
            case SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP: text = "The engine crashed (signal \(status))."
            default: text = "The engine was stopped by signal \(status)."
            }
            text = whileLoading ? text.replacingOccurrences(of: "The engine", with: "While loading the model, the engine") : text
        }
        else
        {
            text = whileLoading ? "The engine stopped while loading the model (exit code \(status))." : "The engine stopped unexpectedly (exit code \(status))."
        }
        if let cause = cause(log: log) { text += " " + cause }
        else if let complaint = lastComplaint(log: log) { text += " Its last message was: " + complaint }
        return text
    }
}

//macOS reuses process ids, so the start time is saved as well
struct EnginePidRecord: Codable, Equatable
{
    var engine: Int32
    var engineStart: Double
    var owner: Int32
    var ownerStart: Double

    static func startTime(of pid: Int32) -> Double?
    {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    }

    static func isRunning(pid: Int32, startedAt: Double) -> Bool
    {
        guard let start = startTime(of: pid) else { return false }
        return abs(start - startedAt) < 0.001
    }

    static func read(_ file: URL) -> EnginePidRecord?
    {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(EnginePidRecord.self, from: data)
    }
}

final class EngineProcess
{
    let engine: Engine
    let options: EngineArguments.Options
    let capabilities: EngineCapabilities
    let pidFile: URL
    private let lock = NSLock() //Used from the pipe reader, the poller and the main thread
    private var process: Process?
    private var watchdog: Process?
    private var watchdogPipe: Pipe?
    private var logLines: [String] = []
    private var partialLine = ""
    private var dots = 0
    private var logReport = EngineLogReport()
    private var stopRequested = false

    static let LOG_LINES_KEPT = 400

    var onLog: ((String) -> Void)?
    var onProgress: ((Double) -> Void)?
    var onPhase: ((EngineLogReport.Phase) -> Void)?
    var onExit: ((Int32) -> Void)?

    init(engine: Engine, options: EngineArguments.Options, capabilities: EngineCapabilities = .unknown, pidFile: URL = AppInfo.enginePidFile)
    {
        self.engine = engine
        self.options = options
        self.capabilities = capabilities
        self.pidFile = pidFile
        logReport.pictureFileBytes = options.pictures?.fileBytes ?? 0
    }

    private func locked<T>(_ body: () -> T) -> T
    {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    var arguments: [String] { EngineArguments.build(engine: engine, options: options, capabilities: capabilities) }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(options.port)")! }
    var isRunning: Bool { locked { process?.isRunning ?? false } }
    var pid: Int32 { locked { process?.processIdentifier ?? 0 } }
    var report: EngineLogReport { locked { logReport } }
    var wasStopped: Bool { locked { stopRequested } }

    //By macOS or another program, and not by this app
    var wasKilled: Bool
    {
        guard let process = locked({ self.process }), !process.isRunning, !wasStopped else { return false }
        return process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
    }

    var recentLog: String { tail(40) }

    func tail(_ count: Int) -> String
    {
        locked { (logLines + (partialLine.isEmpty ? [] : [partialLine])).suffix(count).joined(separator: "\n") }
    }

    func ending(whileLoading: Bool) -> String?
    {
        guard let process = locked({ self.process }), !process.isRunning else { return nil }
        return EngineFailure.describe(reason: process.terminationReason, status: process.terminationStatus, whileLoading: whileLoading, log: tail(60))
    }

    static func freePort() -> Int
    {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        if descriptor < 0 { return 18080 }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = 0
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address)
        {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, length) }
        }
        if bound != 0 { return 18080 }
        let named = withUnsafeMutablePointer(to: &address)
        {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        return named == 0 ? Int(UInt16(bigEndian: address.sin_port)) : 18080
    }

    //Also tries this Mac's own address, as another program there would get the chats
    static func portIsFree(_ port: Int, host: String = "127.0.0.1") -> Bool
    {
        guard (1...65535).contains(port) else { return false }
        for candidate in Set([host, "127.0.0.1"])
        {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            if descriptor < 0 { return false }
            defer { close(descriptor) }
            var yes: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size)) //So a port that was just closed counts as free
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr(candidate)
            address.sin_port = UInt16(port).bigEndian
            let bound = withUnsafePointer(to: &address)
            {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            if bound != 0 { return false }
        }
        return true
    }

    //Proves that this process is the one answering, not another program
    static func isListening(pid: Int32, port: Int) -> Bool
    {
        guard pid > 0 else { return false }
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
        guard used > 0 else { return false }
        for descriptor in descriptors.prefix(Int(used) / stride) where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET)
        {
            var info = socket_fdinfo()
            let wanted = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDSOCKETINFO, &info, wanted) == wanted,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            let local = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            if local == port, tcp.tcpsi_state == Int32(TSI_S_LISTEN) { return true }
        }
        return false
    }

    //Only stops an engine whose app has gone, and only if the start time matches
    static func stopLeftover(pidFile: URL = AppInfo.enginePidFile)
    {
        guard FileManager.default.fileExists(atPath: pidFile.path) else { return }
        guard let record = EnginePidRecord.read(pidFile) else
        {
            //An old or damaged note does not say who owns the engine, so stop nothing
            try? FileManager.default.removeItem(at: pidFile)
            return
        }
        if EnginePidRecord.isRunning(pid: record.owner, startedAt: record.ownerStart) { return }
        if EnginePidRecord.isRunning(pid: record.engine, startedAt: record.engineStart)
        {
            kill(record.engine, SIGTERM)
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline, EnginePidRecord.isRunning(pid: record.engine, startedAt: record.engineStart) { usleep(50_000) }
            //It must not overlap the next load on the card
            if EnginePidRecord.isRunning(pid: record.engine, startedAt: record.engineStart) { kill(record.engine, SIGKILL) }
        }
        try? FileManager.default.removeItem(at: pidFile)
    }

    private func environment() -> [String: String]
    {
        EngineProcess.environment(engine: engine, options: options, base: ProcessInfo.processInfo.environment)
    }

    //A layering's variables win over the engine's, which win over the app's
    static func environment(engine: Engine, options: EngineArguments.Options, base: [String: String]) -> [String: String]
    {
        var environment = base
        for (key, value) in engine.environment { environment[key] = value }
        for (key, value) in options.environment { environment[key] = value }
        //Never on the command line, where any user of this Mac could read the key with ps
        if let key = options.apiKey, !key.isEmpty { environment["LLAMA_API_KEY"] = key }
        else { environment.removeValue(forKey: "LLAMA_API_KEY") }
        return environment
    }

    func start() throws
    {
        try EnginePaths.prepareFolders(namedIn: engine.folderValues + options.folderValues)
        let process = Process()
        process.executableURL = engine.serverURL
        process.arguments = arguments
        process.environment = environment()
        process.currentDirectoryURL = engine.folder

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler =
        { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            self?.consume(String(decoding: data, as: UTF8.self))
        }
        process.terminationHandler =
        { [weak self] finished in
            self?.onExit?(finished.terminationStatus)
        }

        do
        {
            try process.run()
        }
        catch
        {
            pipe.fileHandleForReading.readabilityHandler = nil
            throw EngineError.launchFailed(EngineProcess.explainLaunch(error, server: engine.serverURL))
        }
        locked { self.process = process }
        writePidFile(for: process.processIdentifier)
        startWatchdog(for: process.processIdentifier)
    }

    static func explainLaunch(_ error: Error, server: URL) -> String
    {
        let path = server.path
        if !FileManager.default.fileExists(atPath: path) { return "its program is missing (\(path))." }
        if !FileManager.default.isExecutableFile(atPath: path) { return "its program is not marked as runnable (\(path))." }
        return "\(error.localizedDescription) (\(path)). If it was built on another Mac, macOS may be blocking it, or it may be for a different kind of processor."
    }

    private func writePidFile(for pid: Int32)
    {
        let me = getpid()
        guard let engineStart = EnginePidRecord.startTime(of: pid), let ownerStart = EnginePidRecord.startTime(of: me) else { return }
        let record = EnginePidRecord(engine: pid, engineStart: engineStart, owner: me, ownerStart: ownerStart)
        if let data = try? JSONEncoder().encode(record) { try? data.write(to: pidFile, options: .atomic) }
    }

    //Another copy of the app may have written its own note since
    private func removePidFile(for pid: Int32)
    {
        guard let record = EnginePidRecord.read(pidFile), record.engine == pid, record.owner == getpid() else { return }
        try? FileManager.default.removeItem(at: pidFile)
    }

    //A small shell waits on a pipe and stops the engine if the app crashes
    //"asked" stops it sending a second signal, which would make llama-server quit without saving
    private func startWatchdog(for pid: Int32)
    {
        let script = """
        started=$(ps -o lstart= -p "$0" 2>/dev/null)
        read -r word
        same() { [ -n "$started" ] && [ "$(ps -o lstart= -p "$0" 2>/dev/null)" = "$started" ]; }
        [ "$word" = asked ] || { same && kill -TERM "$0" 2>/dev/null; }
        for _ in 1 2 3 4 5 6 7 8; do same || exit 0; sleep 0.5; done
        same && kill -KILL "$0" 2>/dev/null
        """
        let watchdog = Process()
        watchdog.executableURL = URL(fileURLWithPath: "/bin/sh")
        watchdog.arguments = ["-c", script, String(pid)]
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) //A watchdog that has gone must not take the app with it
        watchdog.standardInput = pipe
        watchdog.standardOutput = FileHandle.nullDevice
        watchdog.standardError = FileHandle.nullDevice
        guard (try? watchdog.run()) != nil else { return }
        try? pipe.fileHandleForReading.close()
        locked
        {
            self.watchdog = watchdog
            self.watchdogPipe = pipe
        }
    }

    private func consume(_ text: String)
    {
        var finished: [String] = []
        lock.lock()
        let phaseBefore = logReport.phase
        //One line at a time, as the engine also logs while it writes a reply
        for (number, piece) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
        {
            if number > 0
            {
                finished.append(partialLine)
                partialLine = ""
            }
            if piece.isEmpty { continue }
            if piece.first == ".", partialLine.allSatisfy({ $0 == "." }) { dots += piece.prefix { $0 == "." }.count }
            partialLine += piece.prefix(max(4000 - partialLine.count, 0)) //A runaway line must not grow without end
        }
        for line in finished { logReport.read(line) }
        logLines.append(contentsOf: finished)
        if logLines.count > EngineProcess.LOG_LINES_KEPT { logLines.removeFirst(logLines.count - EngineProcess.LOG_LINES_KEPT) }
        let progress = min(Double(dots) / 100, 1)
        let phase = logReport.phase
        lock.unlock()

        for line in finished { onLog?(line) }
        if progress > 0 { onProgress?(progress) }
        if phase != phaseBefore { onPhase?(phase) }
    }

    //The /health address gives 503 while loading and 200 when ready
    //A 200 only counts if it is our own engine answering
    func waitUntilReady(timeout: TimeInterval = 600) async throws -> EngineProps
    {
        let deadline = Date().addingTimeInterval(timeout)
        let health = baseURL.appendingPathComponent("health")
        var strangers = 0
        while Date() < deadline
        {
            try Task.checkCancellation()
            guard let process = locked({ self.process }), process.isRunning else
            {
                if wasStopped { throw CancellationError() }
                let reason = ending(whileLoading: true) ?? "The engine stopped while loading the model."
                if EngineFailure.cause(log: tail(60))?.contains("port") == true { throw EngineError.portInUse(options.port) }
                throw EngineError.stopped(reason: reason, log: recentLog)
            }
            var request = URLRequest(url: health)
            request.timeoutInterval = 2
            if let (_, response) = try? await URLSession.shared.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200
            {
                let props = await self.props()
                let listening = EngineProcess.isListening(pid: process.processIdentifier, port: options.port)
                let namesOurModel = props.map { EngineProcess.samePath($0.modelPath, options.modelPath) } ?? false
                if process.isRunning, listening || namesOurModel { return props ?? EngineProps() }
                //Our engine may be about to fail to bind, so look a few more times
                strangers += 1
                if strangers >= 4 { throw EngineError.wrongServer(port: options.port) }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw EngineError.timedOut
    }

    static func samePath(_ left: String, _ right: String) -> Bool
    {
        if left.isEmpty || right.isEmpty { return false }
        if left == right { return true }
        return URL(fileURLWithPath: left).resolvingSymlinksInPath().path == URL(fileURLWithPath: right).resolvingSymlinksInPath().path
    }

    func props() async -> EngineProps?
    {
        var request = URLRequest(url: baseURL.appendingPathComponent("props"))
        request.timeoutInterval = 5
        if let key = options.apiKey, !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return EngineProps.decode(data)
    }

    //Closing the pipe makes the watchdog kill the engine if it has not gone in four seconds
    func stop()
    {
        let (process, watchdogPipe, stoppedBefore): (Process?, Pipe?, Bool) = locked
        {
            let found = (self.process, self.watchdogPipe, stopRequested)
            stopRequested = true
            self.watchdogPipe = nil
            return found
        }
        guard let process else { return }
        if process.isRunning, watchdogPipe != nil || !stoppedBefore { process.terminate() }
        try? watchdogPipe?.fileHandleForWriting.write(contentsOf: Data("asked\n".utf8))
        try? watchdogPipe?.fileHandleForWriting.close()
        removePidFile(for: process.processIdentifier)
    }

    //The next load must not overlap this one in memory
    func waitForExit(timeout: TimeInterval = 5) async
    {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning, Date() < deadline
        {
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if isRunning { kill(pid, SIGKILL) }
    }

    func stopAndWait(timeout: TimeInterval = 5)
    {
        stop()
        waitUntilGone(timeout: timeout)
    }

    //Asking llama-server twice makes it quit without saving
    func waitUntilGone(timeout: TimeInterval = 5)
    {
        let deadline = Date().addingTimeInterval(timeout)
        while isRunning, Date() < deadline { usleep(20_000) }
        if isRunning { kill(pid, SIGKILL) }
    }

    func cleanUpAfterExit()
    {
        let (pid, watchdogPipe): (Int32, Pipe?) = locked
        {
            let pair = (self.process?.processIdentifier ?? 0, self.watchdogPipe)
            self.watchdogPipe = nil
            return pair
        }
        try? watchdogPipe?.fileHandleForWriting.close()
        if pid > 0 { removePidFile(for: pid) }
    }

    struct Memory: Equatable
    {
        var footprintBytes: UInt64 = 0
        var residentBytes: UInt64 = 0

        //The footprint misses a mapped model file, the resident figure misses driver memory
        var inUseBytes: UInt64 { max(footprintBytes, residentBytes) }
    }

    func memory() -> Memory
    {
        let pid = self.pid
        guard pid > 0 else { return Memory() }
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage)
        {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? Memory(footprintBytes: usage.ri_phys_footprint, residentBytes: usage.ri_resident_size) : Memory()
    }

    func memoryBytes() -> UInt64
    {
        memory().inUseBytes
    }

    //A new Metal engine can take over thirty seconds the first time
    static func probe(_ engine: Engine, timeout: TimeInterval = 180) -> EngineCapabilities
    {
        let process = Process()
        process.executableURL = engine.serverURL
        process.arguments = ["--help"]
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in engine.environment where !EnginePaths.isRefused(value) { environment[key] = value }
        process.environment = environment
        process.currentDirectoryURL = engine.folder
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do
        {
            try process.run()
        }
        catch
        {
            return EngineCapabilities(failure: "The engine could not be started: " + explainLaunch(error, server: engine.serverURL))
        }
        //The help is longer than a pipe holds, so waiting first would hang
        var output = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async
        {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut
        {
            kill(process.processIdentifier, SIGKILL)
            return EngineCapabilities(failure: "The engine did not answer when asked for its options.")
        }
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        var capabilities = EngineCapabilities.parse(help: text)
        if capabilities.flags.isEmpty, process.terminationReason == .uncaughtSignal || process.terminationStatus != 0
        {
            let ending = EngineFailure.describe(reason: process.terminationReason, status: process.terminationStatus, whileLoading: false, log: text)
            let lines = text.split(separator: "\n").suffix(6).joined(separator: "\n")
            capabilities.failure = "The engine's program does not run on this Mac (\(engine.serverURL.path)). \(ending)" + (lines.isEmpty ? "" : "\n" + lines)
        }
        return capabilities
    }
}

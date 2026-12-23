import Foundation

//Used instead of Process so one signal reaches everything the program started
//Signals are reset because the app ignores SIGTERM and a child would copy that

struct ChildExit: Equatable
{
    var code: Int32?
    var signal: Int32?

    var text: String
    {
        if let signal { return "It was stopped by signal \(signal)." }
        return "It exited with code \(code ?? 0)."
    }
}

final class ChildProcess: @unchecked Sendable
{
    enum SpawnError: Error, LocalizedError
    {
        case pipes
        case failed(String, Int32)

        var errorDescription: String?
        {
            switch self
            {
            case .pipes: return "The app could not open the pipes it needs to talk to the program."
            case .failed(let path, let code): return "\"\(path)\" could not be started: \(String(cString: strerror(code)))."
            }
        }
    }

    let pid: pid_t
    let input: Int32
    let output: Int32
    let errors: Int32
    private let lock = NSLock()
    private var ended: ChildExit?
    private var inputClosed = false
    private let writeLock = NSLock()
    private var descriptorClosed = false
    private var exitHandler: ((ChildExit) -> Void)?

    deinit
    {
        closeInput()
    }

    private init(pid: pid_t, input: Int32, output: Int32, errors: Int32)
    {
        self.pid = pid
        self.input = input
        self.output = output
        self.errors = errors
    }

    private static let SETSID_FLAG: Int32 = 0x0400 //POSIX_SPAWN_SETSID, which Swift does not import

    static func spawn(executable: String, arguments: [String], environment: [String: String], directory: String? = nil) throws -> ChildProcess
    {
        var pipes: [[Int32]] = []
        for _ in 0..<3
        {
            var ends: [Int32] = [0, 0]
            guard pipe(&ends) == 0 else
            {
                for made in pipes { close(made[0]); close(made[1]) }
                throw SpawnError.pipes
            }
            //Keep clear of 0, 1 and 2, the child's own ends are copied onto those
            for index in 0..<2 where ends[index] < 3
            {
                let moved = fcntl(ends[index], F_DUPFD, 3)
                close(ends[index])
                ends[index] = moved
            }
            pipes.append(ends)
        }
        let (stdinPipe, stdoutPipe, stderrPipe) = (pipes[0], pipes[1], pipes[2])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, stdinPipe[0], 0)
        posix_spawn_file_actions_adddup2(&actions, stdoutPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, stderrPipe[1], 2)
        if let directory { posix_spawn_file_actions_addchdir_np(&actions, directory) }

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var everySignal = sigset_t()
        sigfillset(&everySignal)
        posix_spawnattr_setsigdefault(&attributes, &everySignal)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        //CLOEXEC_DEFAULT closes every file the app has open except the pipes above
        let flags = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT | SETSID_FLAG
        posix_spawnattr_setflags(&attributes, Int16(flags))

        var argv: [UnsafeMutablePointer<CChar>?] = ([executable] + arguments).map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer
        {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, executable, &actions, &attributes, argv, envp)
        close(stdinPipe[0])
        close(stdoutPipe[1])
        close(stderrPipe[1])
        guard result == 0 else
        {
            close(stdinPipe[1])
            close(stdoutPipe[0])
            close(stderrPipe[0])
            throw SpawnError.failed(executable, result)
        }

        //Writing to a program that has gone must give an error, not kill the app with SIGPIPE
        _ = fcntl(stdinPipe[1], F_SETNOSIGPIPE, 1)
        for descriptor in [stdinPipe[1], stdoutPipe[0], stderrPipe[0]]
        {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) //So one child never holds another child's pipes
        }

        let child = ChildProcess(pid: pid, input: stdinPipe[1], output: stdoutPipe[0], errors: stderrPipe[0])
        child.watch()
        return child
    }

    //A dispatch source can miss a program that ends early, a thread cannot
    private func watch()
    {
        let thread = Thread
        { [self] in
            var status: Int32 = 0
            var result: pid_t = -1
            repeat { result = waitpid(pid, &status, 0) } while result == -1 && errno == EINTR
            let low = status & 0x7F
            let exit = low == 0 ? ChildExit(code: (status >> 8) & 0xFF, signal: nil) : ChildExit(code: nil, signal: low)
            lock.lock()
            ended = exit
            let handler = exitHandler
            exitHandler = nil
            lock.unlock()
            handler?(exit)
        }
        thread.stackSize = 64 * 1024
        thread.start()
    }

    func onExit(_ handler: @escaping (ChildExit) -> Void)
    {
        lock.lock()
        if let ended
        {
            lock.unlock()
            handler(ended)
            return
        }
        exitHandler = handler
        lock.unlock()
    }

    func forgetExitHandler()
    {
        lock.withLock { exitHandler = nil }
    }

    var exit: ChildExit?
    {
        lock.withLock { ended }
    }

    var isRunning: Bool
    {
        exit == nil
    }

    var familyAlive: Bool
    {
        if isRunning { return true }
        return kill(-pid, 0) == 0
    }

    func signalFamily(_ signal: Int32)
    {
        if kill(-pid, signal) != 0, isRunning { kill(pid, signal) }
    }

    //Closing stdin tells a stdio server to finish
    func closeInput()
    {
        lock.lock()
        let already = inputClosed
        inputClosed = true
        lock.unlock()
        if already { return }
        //Never close during a write, the number could be given to a new file
        if writeLock.try()
        {
            closeDescriptor()
            writeLock.unlock()
        }
    }

    //Only call with writeLock held
    private func closeDescriptor()
    {
        if !descriptorClosed
        {
            descriptorClosed = true
            close(input)
        }
    }

    //Blocks while the pipe is full
    func write(_ data: Data) -> Bool
    {
        writeLock.lock()
        defer
        {
            if lock.withLock({ inputClosed }) { closeDescriptor() }
            writeLock.unlock()
        }
        if descriptorClosed || lock.withLock({ inputClosed }) { return false }
        return data.withUnsafeBytes
        { (buffer: UnsafeRawBufferPointer) -> Bool in
            var sent = 0
            while sent < buffer.count
            {
                let count = Darwin.write(input, buffer.baseAddress! + sent, buffer.count - sent)
                if count < 0
                {
                    if errno == EINTR { continue }
                    return false
                }
                sent += count
            }
            return true
        }
    }

    func waitForFamily(seconds: TimeInterval) -> Bool
    {
        let deadline = Date().addingTimeInterval(seconds)
        while familyAlive
        {
            if Date() >= deadline { return false }
            usleep(20_000)
        }
        return true
    }
}

final class PipeReader
{
    private let source: DispatchSourceRead
    private let descriptor: Int32

    init(descriptor: Int32, queue: DispatchQueue, onData: @escaping (Data) -> Void, onEnd: @escaping () -> Void)
    {
        self.descriptor = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        let chunkSize = 64 * 1024
        source.setEventHandler
        { [source] in
            var buffer = [UInt8](repeating: 0, count: chunkSize)
            let count = read(descriptor, &buffer, chunkSize)
            if count > 0 { onData(Data(buffer[0..<count])) }
            else if count == 0 || (errno != EINTR && errno != EAGAIN)
            {
                source.cancel()
                onEnd()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
    }

    func stop()
    {
        source.cancel()
    }
}

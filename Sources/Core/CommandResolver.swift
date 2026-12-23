import Foundation

//Apps opened from Finder get a very short PATH, so ask the login shell for the real one

struct SearchPath: Equatable
{
    enum Source: Equatable
    {
        case loginShell(String)
        case fallback(String)
    }

    var folders: [String]
    var source: Source

    var joined: String { folders.joined(separator: ":") }

    static let MINIMAL = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    static func usualFolders(home: String) -> [String]
    {
        ["/opt/homebrew/bin", "/opt/homebrew/sbin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.cargo/bin",
         "\(home)/.bun/bin", "\(home)/.deno/bin", "\(home)/.volta/bin", "\(home)/.asdf/shims",
         "\(home)/.local/share/mise/shims", "\(home)/Library/pnpm", "\(home)/.docker/bin",
         "/Applications/Docker.app/Contents/Resources/bin", "/opt/local/bin"]
    }

    static func merge(_ lists: [[String]]) -> [String]
    {
        var seen = Set<String>()
        var result: [String] = []
        for folder in lists.joined()
        {
            var clean = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            while clean.count > 1, clean.hasSuffix("/") { clean.removeLast() }
            if clean.hasPrefix("/"), seen.insert(clean).inserted { result.append(clean) }
        }
        return result
    }

    static func split(_ path: String?) -> [String]
    {
        (path ?? "").split(separator: ":").map(String.init)
    }

    //Anything with a slash is already a path
    func find(_ command: String, home: String = NSHomeDirectory()) -> String?
    {
        let expanded = SearchPath.expand(command, home: home)
        if expanded.contains("/")
        {
            return SearchPath.isProgram(expanded) ? expanded : nil
        }
        for folder in folders
        {
            let candidate = "\(folder)/\(expanded)"
            if SearchPath.isProgram(candidate) { return candidate }
        }
        return nil
    }

    static func expand(_ command: String, home: String) -> String
    {
        if command == "~" { return home }
        if command.hasPrefix("~/") { return home + command.dropFirst(1) }
        return command
    }

    private static func isProgram(_ path: String) -> Bool
    {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder), !isFolder.boolValue else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    static func hint(for command: String) -> String?
    {
        switch (command as NSString).lastPathComponent.lowercased()
        {
        case "node", "npx", "npm", "pnpm", "yarn":
            return "It comes with Node.js, which does not seem to be installed on this Mac. Install Node.js from nodejs.org."
        case "uv", "uvx":
            return "It comes with uv, which does not seem to be installed on this Mac. Install uv from docs.astral.sh/uv."
        case "python", "python3", "pip", "pip3", "pipx":
            return "It comes with Python, which does not seem to be installed on this Mac. Install Python from python.org."
        case "docker":
            return "It comes with Docker Desktop, which does not seem to be installed on this Mac. Install Docker Desktop from docker.com and open it once."
        case "bun", "bunx":
            return "It comes with Bun, which does not seem to be installed on this Mac. Install Bun from bun.sh."
        case "deno":
            return "It comes with Deno, which does not seem to be installed on this Mac. Install Deno from deno.com."
        default:
            return nil
        }
    }

    func notFound(_ command: String, home: String = NSHomeDirectory()) -> (summary: String, detail: String)
    {
        let expanded = SearchPath.expand(command, home: home)
        if expanded.contains("/")
        {
            var isFolder: ObjCBool = false
            if !FileManager.default.fileExists(atPath: expanded, isDirectory: &isFolder)
            {
                return ("There is no file at \"\(expanded)\".", "The server's \"command\" is a full path, so nowhere else was searched. Check the path in mcp.json.")
            }
            if isFolder.boolValue
            {
                return ("\"\(expanded)\" is a folder, not a program.", "The server's \"command\" must be the program to run. Check the path in mcp.json.")
            }
            return ("\"\(expanded)\" is not allowed to run.", "The file exists but is not marked as a program. In Terminal: chmod +x \"\(expanded)\"")
        }

        var summary = "The command \"\(command)\" was not found."
        if let hint = SearchPath.hint(for: command) { summary += " \(hint)" }
        summary += " Then press Restart."

        var detail: String
        switch source
        {
        case .loginShell(let shell):
            detail = "Searched the folders your login shell (\(shell)) uses, then the usual install places:"
        case .fallback(let reason):
            detail = "\(reason) So only the usual install places were searched:"
        }
        detail += "\n" + folders.joined(separator: "\n")
        detail += "\nIf \"\(command)\" works in Terminal, run \"which \(command)\" there and put that full path in mcp.json as the command."
        return (summary, detail)
    }
}

enum LoginShell
{
    static let START = "__LOCALISE_PATH_START__"
    static let END = "__LOCALISE_PATH_END__"
    static let INTERACTIVE_TIMEOUT: TimeInterval = 4
    static let LOGIN_TIMEOUT: TimeInterval = 3

    static func userShell(environment: [String: String] = ProcessInfo.processInfo.environment) -> String
    {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell
        {
            let path = String(cString: shell)
            if !path.isEmpty { return path }
        }
        if let shell = environment["SHELL"], !shell.isEmpty { return shell }
        return "/bin/zsh"
    }

    //Start-up files can print anything, so the PATH sits between two markers
    static func extract(from output: String) -> String?
    {
        guard let end = output.range(of: END, options: .backwards),
              let start = output.range(of: START, options: .backwards, range: output.startIndex..<end.lowerBound) else { return nil }
        let path = output[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") || path.contains(":/") else { return nil }
        return path
    }

    //Interactive also reads .zshrc, where most people set PATH
    static func ask(shell: String, interactive: Bool, timeout: TimeInterval, environment: [String: String]) -> String?
    {
        var env = environment
        env["DISABLE_AUTO_UPDATE"] = "true" //Stops oh-my-zsh asking to update
        if env["TERM"] == nil { env["TERM"] = "dumb" }
        let script = "printf '\(START)%s\(END)' \"$PATH\""
        let arguments = (interactive ? ["-l", "-i"] : ["-l"]) + ["-c", script]
        guard let child = try? ChildProcess.spawn(executable: shell, arguments: arguments, environment: env) else { return nil }
        child.closeInput()

        //A start-up file that hangs must not hang the app
        let deadline = Date().addingTimeInterval(timeout)
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        var found: String?
        while found == nil
        {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            var descriptor = pollfd(fd: child.output, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(remaining, 0.25) * 1000))
            if ready > 0
            {
                let count = read(child.output, &buffer, buffer.count)
                if count <= 0 { break }
                collected.append(contentsOf: buffer[0..<count])
                if collected.count > 4_000_000 { break }
                found = extract(from: String(decoding: collected, as: UTF8.self))
            }
            else if ready < 0 && errno != EINTR { break }
        }

        //Leave nothing running
        if child.familyAlive
        {
            child.signalFamily(SIGKILL)
            _ = child.waitForFamily(seconds: 1)
        }
        close(child.output)
        close(child.errors)
        return found
    }

    static func searchPath(shell: String = userShell(), environment: [String: String] = ProcessInfo.processInfo.environment,
                           home: String = NSHomeDirectory(), interactiveTimeout: TimeInterval = INTERACTIVE_TIMEOUT,
                           loginTimeout: TimeInterval = LOGIN_TIMEOUT) -> SearchPath
    {
        let own = SearchPath.split(environment["PATH"])
        let usual = SearchPath.usualFolders(home: home)
        guard FileManager.default.isExecutableFile(atPath: shell) else
        {
            return SearchPath(folders: SearchPath.merge([own, SearchPath.MINIMAL, usual]),
                              source: .fallback("Your login shell (\(shell)) could not be found."))
        }
        var answer = ask(shell: shell, interactive: true, timeout: interactiveTimeout, environment: environment)
        if answer == nil { answer = ask(shell: shell, interactive: false, timeout: loginTimeout, environment: environment) }
        guard let answer else
        {
            return SearchPath(folders: SearchPath.merge([own, SearchPath.MINIMAL, usual]),
                              source: .fallback("Your login shell (\(shell)) did not report its PATH in time."))
        }
        return SearchPath(folders: SearchPath.merge([SearchPath.split(answer), own, SearchPath.MINIMAL, usual]), source: .loginShell(shell))
    }
}

final class CommandResolver: @unchecked Sendable
{
    static let shared = CommandResolver()
    private let lock = NSLock()
    private var cached: SearchPath?
    private let work: () -> SearchPath

    init(work: @escaping () -> SearchPath = { LoginShell.searchPath() })
    {
        self.work = work
    }

    //Can take a few seconds, so never call it on the main thread
    func searchPath() -> SearchPath
    {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let fresh = work()
        cached = fresh
        return fresh
    }

    func forget()
    {
        lock.withLock { cached = nil }
    }
}

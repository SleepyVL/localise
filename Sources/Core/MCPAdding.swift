import Foundation

//Adds a tool server from pasted JSON, a command or an address

struct MCPAddingProblem: Error, Equatable
{
    var text: String
}

enum MCPAdding
{
    static func read(_ pasted: String, name: String) throws -> MCPConfig
    {
        var text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw MCPAddingProblem(text: "Paste what the tool's page gives you first.") }
        if text.hasPrefix("{") || isPiece(text)
        {
            //A piece copied from the middle of a file has no braces round it
            if text.hasPrefix("\"") { text = "{" + (text.hasSuffix(",") ? String(text.dropLast()) : text) + "}" }
            do
            {
                let config = try MCPConfig.parse(text)
                if config.servers.isEmpty { throw MCPAddingProblem(text: "That holds no tools.") }
                return config
            }
            catch let problem as MCPConfig.ConfigError { throw MCPAddingProblem(text: problem.localizedDescription) }
        }

        var entry: [String: JSONValue]
        let suggested: String
        if text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://")
        {
            guard !text.contains(where: \.isWhitespace), let host = URL(string: text)?.host else { throw MCPAddingProblem(text: "That address is not complete.") }
            entry = ["url": .string(text)]
            suggested = host
        }
        else
        {
            guard !text.contains(where: \.isNewline) else { throw MCPAddingProblem(text: "Give one command, on one line.") }
            guard var words = words(text) else { throw MCPAddingProblem(text: "A quotation mark in that command is never closed.") }
            //It is not run through a shell, so these would not work
            if let odd = words.first(where: { ["|", "&&", "||", ";", ">", "<", "&"].contains($0) })
            {
                throw MCPAddingProblem(text: "The command holds \"\(odd)\", which only a shell understands. Give the one program that is the tool.")
            }
            if words.first == "env" { words.removeFirst() }
            var environment: [String: JSONValue] = [:]
            while let setting = words.first.flatMap(MCPSecrets.setting)
            {
                environment[setting.name] = .string(setting.value)
                words.removeFirst()
            }
            guard let program = words.first, !program.isEmpty else { throw MCPAddingProblem(text: "That holds no command to start.") }
            //Security: this may be a key, so it is not shown in the error
            guard !program.contains(where: { "=$".contains($0) }) else
            {
                throw MCPAddingProblem(text: "That does not begin with a program. Settings go in front of it as NAME=value, with only letters, numbers and _ in the name.")
            }
            entry = ["command": .string(program), "args": .array(words.dropFirst().map { .string($0) })]
            if !environment.isEmpty { entry["env"] = .object(environment) }
            suggested = toolName(words)
        }
        let given = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPConfig(root: .object(["mcpServers": .object([given.isEmpty ? suggested : given: .object(entry)])]))
    }

    static func isPiece(_ text: String) -> Bool
    {
        guard text.hasPrefix("\""), let end = text.dropFirst().firstIndex(of: "\"") else { return false }
        return text[text.index(after: end)...].first { !$0.isWhitespace } == ":"
    }

    //Only known options are skipped, as an unknown one could be followed by a key
    private struct Runner
    {
        var forms: [[String]] = [[]]
        var alone: Set<String> = []
        var taking: Set<String> = []
    }

    private static let NPX_ALONE: Set<String> = ["-y", "--yes", "--no", "--no-install", "-q", "--quiet", "-s", "--silent", "--offline", "--prefer-offline", "--prefer-online"]
    private static let UV_ALONE: Set<String> = ["-q", "--quiet", "-v", "--verbose", "-n", "--no-cache", "--offline", "--refresh", "--isolated", "--frozen", "--locked", "--no-sync", "--no-project",
                                                "--no-config", "--no-progress"]
    private static let UV_TAKING: Set<String> = ["--from", "--with", "--with-editable", "--with-requirements", "-p", "--python", "--directory", "--project", "--extra", "--group", "--index-url",
                                                 "--extra-index-url", "--default-index", "--index", "--env-file"]
    private static let CONTAINER = Runner(forms: [["run"], ["container", "run"]],
                                          alone: ["-i", "--interactive", "-t", "--tty", "-it", "-ti", "-d", "--detach", "--rm", "--init", "--read-only", "--privileged"],
                                          taking: ["-e", "--env", "--env-file", "-v", "--volume", "--mount", "-p", "--publish", "--name", "--network", "--net", "-u", "--user", "-w", "--workdir",
                                                   "--entrypoint", "--platform", "--pull", "-m", "--memory", "--cpus", "--add-host", "-l", "--label", "-h", "--hostname", "--restart",
                                                   "--cap-add", "--cap-drop", "--security-opt", "--gpus"])
    private static let RUNNERS: [String: Runner] = [
        "npx": Runner(alone: NPX_ALONE, taking: ["-p", "--package"]),
        "npm": Runner(forms: [["exec"], ["x"]], alone: NPX_ALONE, taking: ["--package"]),
        "bunx": Runner(alone: ["--bun"], taking: ["-p", "--package"]),
        "bun": Runner(forms: [["x"], ["run"], []], alone: ["--bun"]),
        "pnpx": Runner(alone: ["-s", "--silent"], taking: ["--package"]),
        "pnpm": Runner(forms: [["dlx"], ["exec"]], alone: ["-s", "--silent"], taking: ["--package"]),
        "yarn": Runner(forms: [["dlx"]], alone: ["-q", "--quiet"], taking: ["-p", "--package"]),
        "node": Runner(alone: ["--no-warnings", "--no-deprecation", "--enable-source-maps", "--experimental-strip-types"], taking: ["-r", "--require", "--import"]),
        "tsx": Runner(alone: ["--no-warnings", "--no-cache"], taking: ["--tsconfig"]),
        "python": Runner(alone: ["-m", "-u", "-B", "-E", "-I", "-O", "-OO", "-P", "-q", "-s", "-S"], taking: ["-W", "-X"]), //What follows -m is the tool
        "ruby": Runner(alone: ["-w"]),
        "deno": Runner(forms: [["run"]], alone: ["-A", "--allow-all", "--allow-net", "--allow-read", "--allow-write", "--allow-env", "--allow-run", "--allow-sys", "--allow-ffi", "--no-prompt", "-q", "--quiet"]),
        "uvx": Runner(alone: UV_ALONE, taking: UV_TAKING),
        "uv": Runner(forms: [["run"], ["tool", "run"]], alone: UV_ALONE, taking: UV_TAKING),
        "pipx": Runner(forms: [["run"]], alone: ["-q", "--quiet", "--no-cache"], taking: ["--spec", "--python"]),
        "docker": CONTAINER, "podman": CONTAINER]

    static func toolName(_ words: [String]) -> String
    {
        let names = [tool(in: words), words.first].compactMap { $0.map(tidy) }
        return names.first { !$0.isEmpty && !MCPSecrets.hasKeyStart($0) } ?? "tool"
    }

    //nil when in doubt, so a key is never taken for the name
    static func tool(in words: [String]) -> String?
    {
        var runner = tidy(words.first ?? "").lowercased()
        if runner.hasPrefix("python") { runner = "python" }
        guard let known = RUNNERS[runner] else { return nil }
        var before: [String] = []
        var index = 1
        while index < words.count
        {
            let word = words[index]
            if word == "--" || known.alone.contains(word) || (word.hasPrefix("-") && word.contains("=")) { index += 1 }
            else if known.taking.contains(word) { index += 2 }
            else if word.hasPrefix("-") { return nil }
            else if known.forms.contains(where: { $0.starts(with: before + [word]) })
            {
                before.append(word)
                index += 1
            }
            else { return known.forms.contains(before) && !MCPSecrets.hasKeyStart(word) ? word : nil }
        }
        return nil
    }

    //Only the host of an address is used, as the rest can hold a key
    private static func tidy(_ word: String) -> String
    {
        if let address = word.range(of: "://")
        {
            let place = word[address.upperBound...].prefix { !"/?#".contains($0) }
            let host = place.split(separator: "@", omittingEmptySubsequences: false).last ?? "" //A name and a password can come before it
            return String(host.prefix { $0 != ":" })
        }
        var pieces = word.split(separator: "/").map(String.init)
        func plain(_ piece: String) -> String
        {
            var name = piece
            for ending in [".py", ".js", ".mjs", ".cjs", ".ts", ".rb", ".git"] where name.hasSuffix(ending) { name = String(name.dropLast(ending.count)) }
            return String(name.prefix { !"@=<>~![:".contains($0) })
        }
        let usual: Set<String> = ["index", "main", "server", "cli", "dist", "build", "src", "lib", "bin"]
        let isScript = ["py", "js", "mjs", "cjs", "ts", "rb"].contains((word as NSString).pathExtension)
        while isScript, pieces.count > 1, usual.contains(plain(pieces.last ?? "")) { pieces.removeLast() }
        return plain(pieces.last ?? "")
    }

    static func outcome(added: [String], among servers: [MCPConfig.Server], isBlock: Bool) throws -> String
    {
        let there = servers.map(\.name).filter { !added.contains($0) }
        let list = there.joined(separator: ", ")
        if added.isEmpty
        {
            if !isBlock { throw MCPAddingProblem(text: "There is a tool named \(list) already. Give this one another name.") }
            throw MCPAddingProblem(text: there.count == 1 ? "There is a tool named \(list) already, so nothing was added. To have both, change the name in the block."
                                                         : "Tools with these names are there already, so nothing was added: \(list). To have both, change the names in the block.")
        }
        let off = servers.filter { added.contains($0.name) && $0.disabled }.count
        let (it, they) = added.count == 1 ? ("It is", "It is") : ("They are", "Those that are switched on are")
        return "Added \(added.joined(separator: ", ")). " + (off == added.count ? "\(it) switched off." : "\(off == 0 ? it : they) starting.")
            + (there.isEmpty ? "" : " Not added, because there is a tool of that name already: \(list).")
    }

    static func isBlock(_ pasted: String) -> Bool
    {
        let text = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("{") || isPiece(text)
    }

    //nil when a quotation mark is never closed
    static func words(_ command: String) -> [String]?
    {
        var words: [String] = []
        var word: String?
        var quote: Character?
        var escaped = false
        for character in command
        {
            if escaped
            {
                word = (word ?? "") + String(character)
                escaped = false
            }
            else if character == "\\" && quote != "'" { escaped = true }
            else if let open = quote
            {
                if character == open { quote = nil } else { word = (word ?? "") + String(character) }
            }
            else if character == "\"" || character == "'"
            {
                quote = character
                word = word ?? "" //Two marks with nothing between them are an empty word
            }
            else if character.isWhitespace
            {
                if let done = word { words.append(done) }
                word = nil
            }
            else { word = (word ?? "") + String(character) }
        }
        if quote != nil || escaped { return nil }
        if let word { words.append(word) }
        return words
    }
}

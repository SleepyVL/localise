import Foundation

//Uses small fake shells, never the real login shell

@discardableResult
func writeProgram(_ folder: URL, _ name: String, _ lines: [String]) -> String
{
    let file = folder.appendingPathComponent(name)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try? (["#!/bin/sh"] + lines).joined(separator: "\n").appending("\n").write(to: file, atomically: true, encoding: .utf8)
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return file.path
}

func runCommandResolverTests() async
{
    let scratch = temporaryFolder("resolver")
    defer { try? FileManager.default.removeItem(at: scratch) }
    let home = scratch.appendingPathComponent("home").path
    let tools = scratch.appendingPathComponent("tools/bin")
    let finderEnvironment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home] //What an app opened from Finder gets
    //The last argument is the script to run
    let runLast = ["for last; do :; done", "eval \"$last\""]

    test("Login shell: the PATH is picked out from between the markers, whatever else is printed")
    {
        let noisy = "Last login: Mon\nWelcome!\n\(LoginShell.START)/opt/homebrew/bin:/usr/bin\(LoginShell.END)\nbye\n"
        expectEqual(LoginShell.extract(from: noisy), "/opt/homebrew/bin:/usr/bin")
        expectEqual(LoginShell.extract(from: "\(LoginShell.START)/a\(LoginShell.END) \(LoginShell.START)/b:/c\(LoginShell.END)"), "/b:/c", "the last one wins")
        expect(LoginShell.extract(from: "no markers here") == nil)
        expect(LoginShell.extract(from: "\(LoginShell.START)/usr/bin") == nil, "cut off before the end marker")
        expect(LoginShell.extract(from: "\(LoginShell.START)\(LoginShell.END)") == nil, "an empty PATH is no use")
        expect(LoginShell.extract(from: "\(LoginShell.START)not a path\(LoginShell.END)") == nil)
    }

    test("Login shell: its PATH is used, with the usual places searched after it")
    {
        let shell = writeProgram(scratch, "shell-good", ["echo 'Last login: today'", "PATH=\"\(tools.path):/usr/bin:/bin\"", "export PATH"] + runLast)
        let path = LoginShell.searchPath(shell: shell, environment: finderEnvironment, home: home)
        expectEqual(path.source, .loginShell(shell))
        expectEqual(Array(path.folders.prefix(3)), [tools.path, "/usr/bin", "/bin"], "the shell's own order comes first")
        expect(path.folders.contains("/usr/sbin"), "the app's own PATH is kept")
        expect(path.folders.contains("/opt/homebrew/bin") && path.folders.contains("\(home)/.local/bin"), "the usual install places are added at the end")
        expectEqual(Set(path.folders).count, path.folders.count, "no folder is listed twice")
    }

    test("Login shell: start-up files that hang, fail or say nothing fall back safely and quickly")
    {
        let marker = scratch.appendingPathComponent("hung.txt")
        //Hangs when interactive, like a .zshrc waiting for a key press
        let fussy = writeProgram(scratch, "shell-fussy", ["if [ \"$2\" = \"-i\" ]; then echo $$ >> \"\(marker.path)\"; sleep 30; fi", "PATH=\"\(tools.path):/usr/bin\""] + runLast)
        var began = Date()
        var path = LoginShell.searchPath(shell: fussy, environment: finderEnvironment, home: home, interactiveTimeout: 0.5, loginTimeout: 2)
        expectEqual(path.source, .loginShell(fussy), "the second, plainer attempt answered")
        expectEqual(path.folders.first, tools.path)
        expect(Date().timeIntervalSince(began) < 2.5, "took \(Date().timeIntervalSince(began)) s")
        let hung = markerLines(marker).compactMap { Int32($0) }
        expectEqual(hung.count, 1)
        expect(hung.allSatisfy { !isAlive($0) }, "the shell that hung was not left running")

        let dead = writeProgram(scratch, "shell-dead", ["sleep 30"])
        began = Date()
        path = LoginShell.searchPath(shell: dead, environment: finderEnvironment, home: home, interactiveTimeout: 0.4, loginTimeout: 0.4)
        expect(Date().timeIntervalSince(began) < 3, "took \(Date().timeIntervalSince(began)) s")
        if case .fallback(let reason) = path.source { expect(reason.contains("did not report its PATH"), reason) } else { expect(false, "should have fallen back") }
        expectEqual(Array(path.folders.prefix(4)), ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
        expect(path.folders.contains("/opt/homebrew/bin") && path.folders.contains("/usr/local/bin"))

        let broken = writeProgram(scratch, "shell-broken", ["echo 'zsh: command not found: compdef' >&2", "echo 'PATH is a secret'", "exit 1"])
        path = LoginShell.searchPath(shell: broken, environment: finderEnvironment, home: home, interactiveTimeout: 1, loginTimeout: 1)
        if case .fallback = path.source {} else { expect(false, "should have fallen back") }
        path = LoginShell.searchPath(shell: scratch.path + "/no-such-shell", environment: finderEnvironment, home: home)
        if case .fallback(let reason) = path.source { expect(reason.contains("could not be found"), reason) } else { expect(false, "should have fallen back") }
        expect(path.folders.contains("/usr/bin"))
    }

    test("Commands: found the way a shell finds them")
    {
        writeProgram(tools, "npx", ["exit 0"])
        try? "not a program".write(to: tools.appendingPathComponent("readme"), atomically: true, encoding: .utf8)
        try? FileManager.default.createDirectory(at: tools.appendingPathComponent("node"), withIntermediateDirectories: true)
        writeProgram(URL(fileURLWithPath: home).appendingPathComponent("bin"), "mine", ["exit 0"])
        let path = SearchPath(folders: ["/nowhere", tools.path, "/usr/bin"], source: .loginShell("/bin/zsh"))
        expectEqual(path.find("npx", home: home), tools.path + "/npx")
        expectEqual(path.find("python3", home: home), "/usr/bin/python3")
        expect(path.find("readme", home: home) == nil, "a file that is not marked as a program is not a command")
        expect(path.find("node", home: home) == nil, "a folder is not a command")
        expectEqual(path.find(tools.path + "/npx", home: home), tools.path + "/npx", "a full path is used as it is")
        expectEqual(path.find("~/bin/mine", home: home), home + "/bin/mine")
        expect(path.find("/usr/bin/definitely-not-here", home: home) == nil)
        expect(SearchPath(folders: [], source: .fallback("")).find("npx", home: home) == nil)
        expectEqual(SearchPath.merge([["/a/", "/b", "relative", ""], ["/a", " /c "]]), ["/a", "/b", "/c"])
    }

    test("Commands: a missing one says which, what to install and where the app looked")
    {
        let path = SearchPath(folders: ["/opt/homebrew/bin", "/usr/bin", "/bin"], source: .loginShell("/bin/zsh"))
        var report = path.notFound("npx", home: home)
        expectEqual(report.summary, "The command \"npx\" was not found. It comes with Node.js, which does not seem to be installed on this Mac. Install Node.js from nodejs.org. Then press Restart.")
        expect(report.detail.contains("your login shell (/bin/zsh)"), report.detail)
        expect(report.detail.contains("/opt/homebrew/bin\n/usr/bin\n/bin"), "every folder searched is listed, in order")
        expect(report.detail.contains("which npx"), "and it says how to find it by hand")
        expect(path.notFound("uvx", home: home).summary.contains("uv from docs.astral.sh/uv"))
        expect(path.notFound("docker", home: home).summary.contains("Docker Desktop"))
        expectEqual(path.notFound("my-own-tool", home: home).summary, "The command \"my-own-tool\" was not found. Then press Restart.")

        let fallback = SearchPath(folders: ["/usr/bin"], source: .fallback("Your login shell (/bin/zsh) did not report its PATH in time."))
        expect(fallback.notFound("node", home: home).detail.hasPrefix("Your login shell (/bin/zsh) did not report its PATH in time. So only the usual install places were searched:"))

        report = path.notFound("/opt/tools/server", home: home)
        expectEqual(report.summary, "There is no file at \"/opt/tools/server\".")
        report = path.notFound(tools.path, home: home)
        expect(report.summary.contains("is a folder"), report.summary)
        report = path.notFound(tools.path + "/readme", home: home)
        expect(report.summary.contains("is not allowed to run") && report.detail.contains("chmod +x"), report.summary)
    }

    test("Commands: the shell is asked once, and again only after Restart")
    {
        var asked = 0
        let resolver = CommandResolver
        {
            asked += 1
            return SearchPath(folders: ["/usr/bin"], source: .loginShell("/bin/zsh"))
        }
        _ = resolver.searchPath()
        _ = resolver.searchPath()
        expectEqual(asked, 1)
        resolver.forget()
        _ = resolver.searchPath()
        expectEqual(asked, 2)
    }

    await asyncTest("Commands: a server whose command is only on the login shell's PATH starts, and one that is missing explains itself")
    {
        //"npx" only exists in the folder the fake shell reports
        writeProgram(tools, "npx", ["exec /usr/bin/python3 \"$@\""])
        let shell = writeProgram(scratch, "shell-good", ["PATH=\"\(tools.path):/usr/bin:/bin\""] + runLast)
        let resolver = CommandResolver { LoginShell.searchPath(shell: shell, environment: finderEnvironment, home: home) }
        let stub = TestRun.testsFolder + "/stub_mcp_server.py"
        //Only made-up names here, a test must never run a real "uvx" or "npx"
        let config = MCPConfig(root: .object(["mcpServers": .object([
            "viaShell": .object(["command": .string("npx"), "args": .array([.string(stub), .string("--extras")])]),
            "oneLine": .object(["command": .string("npx \(stub)")]),
            "noNode": .object(["command": .string("node-that-is-not-installed"), "args": .array([.string("server.js")])]),
            "badFolder": .object(["command": .string("npx"), "args": .array([.string(stub)]), "cwd": .string("/no/such/folder")])
        ])]))
        let manager = MCPManager(resolver: resolver)
        await manager.apply(config)
        func state(_ name: String) -> MCPManager.ServerState { manager.states.first { $0.id == name }! }

        expectEqual(state("viaShell").status, .running)
        let seen = await manager.call(server: "viaShell", tool: "path", arguments: .object([:]))
        expect(seen.text.hasPrefix(tools.path + ":/usr/bin:/bin"), "the server is given the same PATH it was found on: \(seen.text)")
        expectEqual(state("oneLine").status, .running, "a whole command line written in \"command\" is split up")

        if case .failed(let reason) = state("noNode").status
        {
            expectEqual(reason, "The command \"node-that-is-not-installed\" was not found. Then press Restart.")
        }
        else { expect(false, "should have failed") }
        expect(state("noNode").detail.contains(tools.path) && state("noNode").detail.contains(shell), state("noNode").detail)
        expectEqual(state("badFolder").status, .failed("The folder \"/no/such/folder\" set as this server's \"cwd\" does not exist."))

        //Found after a Restart, without quitting the app
        writeProgram(tools, "node-that-is-not-installed", ["shift", "exec /usr/bin/python3 \"\(stub)\""])
        await manager.restart("noNode")
        expectEqual(state("noNode").status, .running, state("noNode").detail)
        manager.stopAll()
    }
}

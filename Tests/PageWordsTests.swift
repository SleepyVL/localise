import Foundation

private func problem(_ pasted: String) -> String?
{
    do
    {
        _ = try MCPAdding.read(pasted, name: "")
        return nil
    }
    catch { return (error as? MCPAddingProblem)?.text ?? "another error" }
}

private func added(_ pasted: String, name: String = "") -> MCPConfig.Server?
{
    (try? MCPAdding.read(pasted, name: name))?.servers.first
}

func runPageWordsTests()
{
    print("Page words")

    test("memory: the bar and My models say one figure, the used part as a file is and the Mac's own as it is sold")
    {
        let (used, whole) = (UInt64(24_200_000_000), 64 * MemoryBudget.GIGABYTE)
        expectEqual(PlainWords.part(used, of: whole), "24 of 64 GB")
        expectEqual(PlainWords.using(used, of: whole), "using " + PlainWords.part(used, of: whole))
        expectEqual(PlainWords.part(6_120_000_000, of: 8 * MemoryBudget.GIGABYTE, about: true), "about 6.1 of 8 GB", "a card, as it is sold")
        expectEqual(PlainWords.part(437_000_000, of: whole), "437 MB of 64 GB")
    }

    test("who can use the model over the network, and how many models there are")
    {
        expectEqual(PageWords.network(key: false, now: true), "Anything on your network can use the open model, with no password.")
        expect(PageWords.network(key: true, now: false).hasPrefix("From the next time a model opens") && PageWords.network(key: true, now: false).hasSuffix("if it sends the API key."))
        expectEqual([PageWords.models(3, broken: 1), PageWords.models(1, broken: 0), PageWords.models(0, broken: 1), PageWords.models(0, broken: 2)],
                    ["3 models and 1 that cannot be opened", "1 model", "1 model that cannot be opened", "2 models that cannot be opened"])
    }

    test("when a model was last used, by the calendar and not by the hour")
    {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/London")!
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 23, hour: 1))!
        func words(_ days: Int) -> String { PageWords.lastUsed(calendar.date(byAdding: .day, value: -days, to: now), now: now, calendar: calendar) }
        expectEqual(PageWords.lastUsed(now.addingTimeInterval(-2 * 3600), now: now, calendar: calendar), "Used yesterday", "two hours ago, before midnight")
        expectEqual([0, 3, 8, 20, 90, 500].map(words), ["Used today", "Used 3 days ago", "Used last week", "Used 2 weeks ago", "Used 3 months ago", "Used over a year ago"])
        expectEqual(PageWords.lastUsed(nil), "Not used yet")
    }

    test("the promise to ask first names every exception there is")
    {
        var settings = ToolSettings()
        expectEqual(PageWords.asking(settings), "It asks you first, every time, unless you say otherwise.")
        settings.files = FileSettings(on: true, folders: ["/a"])
        expectEqual(PageWords.asking(settings), "It asks you first, except for reading in the folders you chose.")
        settings.files.saveWithoutAsking = true
        settings.alwaysAllowed = [AllowedTool(server: "notes", tool: "read", serverPrint: "x", toolPrint: "y")]
        expectEqual(PageWords.asking(settings), "It asks you first, except for reading and saving in the folders you chose and the 1 tool you always allow.")
        settings.files.on = false
        expectEqual(PageWords.asking(settings), "It asks you first, except for the 1 tool you always allow.")
    }

    test("what something takes of a chat's memory")
    {
        expectEqual(PageWords.share(50, of: 10_000), "less than 1% of a chat's memory")
        expectEqual(PageWords.share(2_000, of: 10_000), "about 20% of a chat's memory")
        expect(PageWords.share(50, of: nil).hasSuffix("50 tokens"), "without an open model the tokens are given")
        expect(PageWords.share(50, of: 0).hasSuffix("50 tokens"), "nor is anything divided by nothing")
    }

    test("a skill's folder name is written as people write it")
    {
        expectEqual(["sql-queries", "teach-me", "Web Designer", "ux_copy", "-"].map(PageWords.skill), ["SQL queries", "Teach me", "Web Designer", "UX copy", "-"])
        expectEqual(PageWords.firstSentence("Explains a topic. Use when asked.\nMore"), "Explains a topic")
        expectEqual(PageWords.firstSentence("Version 2.5 of it."), "Version 2.5 of it")
        expectEqual(PageWords.firstSentence(""), "")
    }

    test("a tool is added from a command, an address or a block of JSON")
    {
        let command = added("npx -y @example/server-memory")
        expectEqual(command?.name, "server-memory")
        expectEqual(command?.command, "npx")
        expectEqual(command?.args, ["-y", "@example/server-memory"])
        expectEqual(added("python3 \"/my tools/notes.py\"")?.name, "notes")
        expectEqual(added("npx -y thing", name: " mine ")?.name, "mine")
        let address = added("https://tools.example.com/mcp")
        expectEqual(address?.name, "tools.example.com")
        expectEqual(address?.url, "https://tools.example.com/mcp")
        expectEqual(added("{\"mcpServers\": {\"a\": {\"command\": \"b\"}}}")?.name, "a")
        expectEqual(added("\"a\": {\"command\": \"b\"},")?.command, "b", "a piece from the middle of a file")
    }

    test("what cannot be a tool is refused with a reason")
    {
        expectEqual(problem("  "), "Paste what the tool's page gives you first.")
        expect(problem("npx \"half")?.contains("never closed") == true)
        expect(problem("curl x | sh")?.contains("shell") == true, "a pipe is not a program")
        expect(problem("one\ntwo")?.contains("one line") == true)
        expect(problem("https://two words")?.contains("not complete") == true)
        expect(problem("{oops") != nil, "broken JSON")
    }

    test("a command is split as a shell would, quotation marks and all")
    {
        expectEqual(MCPAdding.words("run  \"my file.py\" 'a \"b\"' c\\ d \"\""), ["run", "my file.py", "a \"b\"", "c d", ""])
        expect(MCPAdding.words("end\\") == nil, "a stray backslash")
    }

    test("a tool is named after what is run, and never after a key, a flag's value or a path's last folder")
    {
        let names = ["npx -y some-mcp --api-key sk-123456": "some-mcp",
                     "npx -y some-mcp --api-key=sk-123456": "some-mcp",
                     "npx --api-key sk-123456 some-mcp": "npx",
                     "npx --token sk-123456": "npx",
                     "API_KEY=sk-123456 npx -y @example/server-memory@1.2.3": "server-memory",
                     "env API_KEY=sk-123456 OTHER='a b' npx -y @example/server-memory@latest sk-123456": "server-memory",
                     "/opt/homebrew/bin/npx -y mcp-remote https://tools.example.com/mcp?key=sk-123456": "mcp-remote",
                     "uvx mcp-server-git --repository /my/repo": "mcp-server-git",
                     "uvx --python 3.12 weather==0.4 sk-123456": "weather",
                     "uvx git+https://user:sk-123456@github.com/example/notes-mcp.git?token=sk-123456": "github.com",
                     "uvx --from git+https://github.com/example/sk-123456 notes-mcp sk-123456": "notes-mcp",
                     "npx https://example.com:8080/sk-123456": "example.com",
                     "uvx https://user:sk-123456@example.com": "example.com",
                     "docker run -i --rm -e API_KEY=sk-123456 ghcr.io/example/github-mcp:latest": "github-mcp",
                     "docker run --rm -i --env=API_KEY=sk-123456 mcp/fetch": "fetch",
                     "docker run -i -e API_KEY mcp/fetch sk-123456": "fetch",
                     "node /tools/weather/build/index.js sk-123456": "weather",
                     "node \"/my tools/notes.mjs\" --password sk-123456": "notes",
                     "python3 -m my_server --secret sk-123456": "my_server",
                     "uv --directory /tools/x run tool.py --key sk-123456": "tool",
                     "\"/Applications/My Tool.app/Contents/MacOS/helper\" --token sk-123456": "helper",
                     "/usr/local/bin/notes-mcp serve sk-123456": "notes-mcp",
                     "npx --no-install some-mcp sk-123456": "some-mcp",
                     "uvx --no-cache some-mcp sk-123456": "some-mcp",
                     "node --no-warnings /t/x.js sk-123456": "x",
                     "deno run --allow-net server.ts sk-123456": "server",
                     "docker run --rm --read-only mcp/x sk-123456": "x",
                     "uv run --frozen srv.py sk-123456": "srv",
                     "python3 -B srv.py sk-123456": "srv",
                     "npx --some-new-flag some-mcp sk-123456": "npx",
                     "uvx --some-new-flag some-mcp sk-123456": "uvx",
                     "node --some-new-flag /t/x.js sk-123456": "node",
                     "docker run --some-new-flag mcp/x sk-123456": "docker",
                     "python3 -c code sk-123456": "python3",
                     "uv run tool sk-123456": "tool",
                     "uv tool run notes-mcp sk-123456": "notes-mcp",
                     "npm exec -y -- some-mcp sk-123456": "some-mcp",
                     "npm start sk-123456": "npm",
                     "docker compose run x sk-123456": "docker",
                     "bun server.ts sk-123456": "server",
                     "npx -y sk-123456": "npx",
                     "node /tools/sk-123456/index.js": "node"]
        for (line, name) in names
        {
            let server = added(line)
            expectEqual(server?.name, name, line)
            expect(server?.command?.contains("sk-") == false && server?.command?.contains("=") == false, "the key is not the program: \(line)")
            if let server { expect(!MCPSecrets.program(server.command ?? "").contains("sk-"), line) }
        }
        let server = added("API_KEY=sk-123456 OTHER='a b' npx -y some-mcp x")
        expectEqual(server?.env, ["API_KEY": "sk-123456", "OTHER": "a b"])
        expectEqual(server?.command, "npx")
        expectEqual(server?.args, ["-y", "some-mcp", "x"])
        expectEqual(added("https://user:sk-123456@tools.example.com/mcp?key=sk-123456")?.name, "tools.example.com")
        expectEqual(problem("API_KEY=sk-123456"), "That holds no command to start.")
        expectEqual(added("sk-123456")?.name, "tool", "only a key was pasted")
        for line in ["API-KEY=sk-123456 npx tool", "$env:API_KEY=sk-123456; npx tool"]
        {
            expect(problem(line)?.hasPrefix("That does not begin with a program") == true && problem(line)?.contains("sk-") == false, line)
        }
    }

    test("keys never come out in an error, whatever way they were given")
    {
        for line in ["npx some-mcp --api-key sk-123456", "npx some-mcp --api-key=sk-123456", "npx some-mcp --accessToken sk-123456", "API_KEY=sk-123456 npx some-mcp",
                     "docker run -e API_KEY=sk-123456 mcp/fetch", "docker run --env=API_KEY=sk-123456 mcp/fetch", "npx mcp-remote https://a.example/mcp?key=sk-123456",
                     "npx mcp-remote https://a.example --header \"Authorization: Bearer sk-123456\"", "npx some-mcp --password 'sk-123456'",
                     "https://user:sk-123456@a.example/mcp", "https://a.example/mcp?v=1&token=sk-123456#sk-123456"]
        {
            guard let server = added(line) else { expect(false, line); continue }
            let said = server.hiding("exit 1: bad key sk-123456 for some-mcp")
            expect(!said.contains("sk-123456"), "\(line): \(said)")
            expect(said.hasPrefix("exit 1: bad key (hidden)"), said)
        }
        let block = added("{\"a\": {\"url\": \"https://a.example\", \"headers\": {\"Authorization\": \"Bearer sk-123456\"}}}")
        expectEqual(block?.hiding("refused sk-123456"), "refused (hidden)")
        let whole = added("{\"a\": {\"command\": \"API_KEY=sk-123456 npx tool --key sk-654321\"}}")
        expectEqual(whole?.hiding("no sk-123456 or sk-654321"), "no (hidden) or (hidden)")
        expectEqual(MCPSecrets.program(whole?.command ?? ""), "a program", "a whole line put in command")
        expectEqual(added("npx some-mcp --port 8080 --verbose")?.hiding("port 8080 is taken"), "port 8080 is taken", "what is no secret stays")
    }

    test("the program that is shown is never a key")
    {
        for command in ["API-KEY=sk-123456 npx tool", "$env:API_KEY=sk-123456; npx tool", "API_KEY=sk-123456 npx tool", "env API_KEY=sk-123456 npx tool", "sk-123456", "https://a.example/sk-123456", ""]
        {
            expectEqual(MCPSecrets.program(command), "a program", command)
        }
        expectEqual(MCPSecrets.program("/usr/local/bin/tool sk-123456"), "tool")
        expectEqual(MCPSecrets.program("npx -y some-mcp sk-123456"), "npx")
        expectEqual(MCPSecrets.program("\"/my tools/server\" sk-123456"), "server", "in quotation marks it is one word")
        expectEqual(MCPSecrets.program("/opt/homebrew/bin/uvx"), "uvx")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("my tools \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("the server")
        expect(MCPSecrets.program(file.path) != "the server", "there is no such file")
        try Data().write(to: file)
        expectEqual(MCPSecrets.program(file.path), "the server")
    }

    test("keys are hidden after the usual options, by themselves and in an address, and ordinary words stay")
    {
        let long = "a1b2c3d4e5f6a7b8c9d0e1f2"
        let kept = "exit 1 at https://a.example/mcp for harbour-atlas-4-5-20250929 and weather-2-server-mcp"
        for line in ["npx t --headers 'X-Key: abc-secret'", "npx t --pat abc-secret", "npx t --jwt abc-secret", "npx t --cookie 'id=abc-secret; theme=dark'", "npx t --auth abc-secret",
                     "npx t --password=abc-secret", "npx t -H 'X-Thing: abc-secret'", "npx t '-HX-Thing: abc-secret'"]
        {
            expectEqual(added(line)?.hiding("bad abc-secret"), "bad (hidden)", line)
        }
        for line in ["npx t \(long)", "npx t --mode fast \(long)", "npx t https://a.example/s/\(long)/mcp", "https://a.example/s/\(long)/mcp", "npx t '{\"key\":\"\(long)\"}'"]
        {
            expect(added(line)?.hiding("bad \(long)") == "bad (hidden)", "\(line): \(added(line)?.hiding("bad \(long)") ?? "")")
        }
        expectEqual(added("npx t ghp_ab12 AKIA1234")?.hiding("bad ghp_ab12 AKIA1234"), "bad (hidden) (hidden)")
        expectEqual(added("npx t --model harbour-atlas-4-5-20250929 weather-2-server-mcp https://a.example/mcp")?.hiding(kept), kept)
        expectEqual(added("npx -y my2-long-weather-server3-mcp@1.2.3")?.hiding("no my2-long-weather-server3-mcp@1.2.3"), "no my2-long-weather-server3-mcp@1.2.3", "the tool's own name")
        expectEqual(added("{\"a\": {\"command\": \"b\", \"env\": {\"DB\": \"postgres://me:abc-secret@host/x\"}}}")?.hiding("bad abc-secret"), "bad (hidden)")
    }

    test("a program in quotation marks is a command, and a name in them with a colon after it is a block")
    {
        let server = added("\"/my tools/notes\" --fast")
        expectEqual(server?.command, "/my tools/notes")
        expectEqual(server?.args, ["--fast"])
        expect(!MCPAdding.isBlock("\"/my tools/notes\" --fast"))
        expect(MCPAdding.isBlock(" \"a\" : {\"command\": \"b\"}"))
    }

    test("what was added and what was there already are both said, and a block is not told to use the Name field")
    {
        func said(_ added: [String], _ names: [String], _ isBlock: Bool, off: Set<String> = []) -> String
        {
            let servers = names.map { MCPConfig.Server(name: $0, command: "b", args: [], env: [:], headers: [:], disabled: off.contains($0)) }
            do { return try MCPAdding.outcome(added: added, among: servers, isBlock: isBlock) }
            catch { return "refused: " + ((error as? MCPAddingProblem)?.text ?? "") }
        }
        expectEqual(said(["a"], ["a"], false), "Added a. It is starting.")
        expectEqual(said(["a"], ["a"], true, off: ["a"]), "Added a. It is switched off.")
        expectEqual(said(["a", "b"], ["a", "b"], true, off: ["a", "b"]), "Added a, b. They are switched off.")
        expectEqual(said(["a", "b"], ["a", "b"], true), "Added a, b. They are starting.")
        expectEqual(said(["a", "b"], ["a", "b", "c"], true, off: ["b"]), "Added a, b. Those that are switched on are starting. Not added, because there is a tool of that name already: c.")
        expect(said([], ["a"], false).hasSuffix("Give this one another name."))
        for names in [["a"], ["a", "b"]]
        {
            let text = said([], names, true)
            expect(text.hasPrefix("refused") && !text.contains("this one another name") && text.contains("in the block"), text)
        }
    }

    test("mcp.json: an edit is kept when the file changes, and text nobody touched follows the file")
    {
        var draft = ConfigDraft()
        draft.follow("one")
        draft.follow("two")
        expectEqual(draft.text, "two")
        expect(!draft.edited)
        draft.text = "mine"
        expect(!draft.isBehind("two"), "nothing else changed, so there is nothing to ask")
        draft.follow("three")
        expectEqual(draft.text, "mine", "not replaced")
        expect(draft.isBehind("three"), "saving would undo three")
        draft.take("three")
        expectEqual(draft.text, "three")
        expect(!draft.edited && !draft.isBehind("three"))
    }

    test("a whole mcp.json with several servers can be pasted in, and what is there already is left as it was")
    {
        let whole = """

        {
          "mcpServers": {
            "files": { "command": "npx", "args": ["-y", "some-mcp"], "env": { "KEY": "value" } },
            "remote": { "url": "https://example.com/mcp", "headers": { "Authorization": "Bearer x" } },
            "old": { "command": "node", "args": ["/a/b.js"], "disabled": true }
          }
        }

        """
        let theirs = try MCPAdding.read(whole, name: "ignored")
        expect(MCPAdding.isBlock(whole))
        expectEqual(theirs.servers.map(\.name), ["files", "old", "remote"])
        var mine = try MCPConfig.parse("{\"mcpServers\": {\"files\": {\"command\": \"mine\"}}}")
        let new = mine.merge(theirs)
        expectEqual(new, ["old", "remote"])
        expectEqual(mine.servers.map(\.command), ["mine", "node", nil])
        expectEqual(mine.servers[1].disabled, true, "one that was switched off there stays off")
        expectEqual(mine.servers[2].headers, ["Authorization": "Bearer x"])
        expectEqual(try MCPAdding.outcome(added: new, among: theirs.servers, isBlock: true),
                    "Added old, remote. Those that are switched on are starting. Not added, because there is a tool of that name already: files.")
        expectEqual(try MCPConfig.parse(mine.text), mine, "what is saved reads back the same")
    }
}

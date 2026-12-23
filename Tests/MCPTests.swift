import Foundation

func runMCPProtocolTests()
{
    test("JSON-RPC: requests and notifications are written correctly")
    {
        let request = JSONValue.parse(JSONRPC.request(id: 3, method: "tools/list", params: .object(["cursor": .string("x")])))!
        expectEqual(request["jsonrpc"]?.stringValue, "2.0")
        expectEqual(request["id"]?.intValue, 3)
        expectEqual(request["method"]?.stringValue, "tools/list")
        expectEqual(request["params"]?["cursor"]?.stringValue, "x")
        expect(String(decoding: JSONRPC.request(id: 3, method: "ping"), as: UTF8.self).contains("\"id\":3"), "the id is a whole number")

        let notification = JSONValue.parse(JSONRPC.notification(method: "notifications/initialized"))!
        expect(notification["id"] == nil, "a notification has no id")
    }

    test("JSON-RPC: replies, errors, server requests and notifications are told apart")
    {
        expectEqual(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}".utf8)),
                    .response(id: 1, result: .object(["ok": .bool(true)])))
        expectEqual(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"id\":2,\"error\":{\"code\":-32601,\"message\":\"nope\"}}".utf8)),
                    .failure(id: 2, error: JSONRPCError(code: -32601, message: "nope")))
        expectEqual(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"method\":\"ping\"}".utf8)),
                    .request(id: .string("abc"), method: "ping", params: nil))
        expectEqual(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}".utf8)),
                    .notification(method: "notifications/tools/list_changed", params: nil))
        expect(JSONRPC.decode(Data("garbage".utf8)) == nil)
        expectEqual(JSONRPC.decodeAll(Data("[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":1},{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":2}]".utf8)).count, 2)
    }

    test("Stdio framing: one message per line, whatever the chunk boundaries")
    {
        var framer = LineFramer()
        var lines = framer.feed(Data("{\"a\":1}\n{\"b\"".utf8))
        expectEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["{\"a\":1}"])
        lines = framer.feed(Data(":2}\r\n\n{\"c\":3}".utf8))
        expectEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["{\"b\":2}"], "blank lines are skipped, the unfinished one waits")
        lines = framer.feed(Data("\n".utf8))
        expectEqual(lines.map { String(decoding: $0, as: UTF8.self) }, ["{\"c\":3}"])
        expectEqual(LineFramer.frame(Data("{}".utf8)), Data("{}\n".utf8))
    }

    test("HTTP framing: a reply may be plain JSON or an event stream")
    {
        let plain = MCPHTTPTransport.messages(contentType: "application/json; charset=utf-8", body: Data("{\"id\":1}".utf8))
        expectEqual(plain.map { String(decoding: $0, as: UTF8.self) }, ["{\"id\":1}"])
        let stream = "event: message\ndata: {\"id\":1}\n\n: ping\n\nevent: message\ndata: {\"id\":2}\n\n"
        let events = MCPHTTPTransport.messages(contentType: "text/event-stream", body: Data(stream.utf8))
        expectEqual(events.map { String(decoding: $0, as: UTF8.self) }, ["{\"id\":1}", "{\"id\":2}"])
        expectEqual(MCPHTTPTransport.messages(contentType: "application/json", body: Data()).count, 0)
    }

    test("HTTP framing: requests carry the right headers")
    {
        let transport = MCPHTTPTransport(url: URL(string: "http://127.0.0.1:9/mcp")!, headers: ["Authorization": "Bearer test-token"])
        transport.protocolVersion = "2025-06-18"
        let request = transport.request(for: Data("{}".utf8))
        expectEqual(request.httpMethod, "POST")
        expectEqual(request.value(forHTTPHeaderField: "Accept"), "application/json, text/event-stream")
        expectEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        expectEqual(request.value(forHTTPHeaderField: "MCP-Protocol-Version"), "2025-06-18")
        expectEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
    }

    test("mcp.json: servers are read, and unknown settings survive")
    {
        let text = """
        {"mcpServers":{
          "files":{"command":"npx","args":["-y","server-files","/tmp"],"env":{"KEY":"value"},"custom":"keep me"},
          "remote":{"url":"https://example.com/mcp","headers":{"Authorization":"Bearer x"},"disabled":true}
        },"otherTopLevel":1}
        """
        var config = try MCPConfig.parse(text)
        let servers = config.servers
        expectEqual(servers.map { $0.name }, ["files", "remote"])
        expectEqual(servers[0].command, "npx")
        expectEqual(servers[0].args, ["-y", "server-files", "/tmp"])
        expectEqual(servers[0].env, ["KEY": "value"])
        expectEqual(servers[0].disabled, false)
        expect(servers[1].isRemote && servers[1].disabled)

        config.setDisabled(true, server: "files")
        config.setDisabled(false, server: "remote")
        expectEqual(config.servers.map { $0.disabled }, [true, false])
        expectEqual(config.root["mcpServers"]?["files"]?["custom"]?.stringValue, "keep me")
        expectEqual(config.root["otherTopLevel"]?.intValue, 1)
        expectEqual(try MCPConfig.parse(config.text), config, "what is saved reads back the same")
    }

    test("mcp.json: mistakes are explained")
    {
        func failure(_ text: String) -> MCPConfig.ConfigError?
        {
            do { _ = try MCPConfig.parse(text); return nil }
            catch { return error as? MCPConfig.ConfigError }
        }
        expectEqual(failure("{ nope"), .notJSON)
        expectEqual(failure("[1, 2]"), .notJSON)
        expectEqual(failure("{\"settings\":{}}"), .missingServers)
        expectEqual(failure("{}"), .missingServers)
        expectEqual(failure("{\"mcpServers\":{\"x\":{\"args\":[]}}}"), .badServer("x"))
        expect(failure(MCPConfig.EMPTY_TEXT) == nil)
    }

    test("mcp.json: the shapes other apps write are accepted")
    {
        //The usual layout, "mcpServers" with a command or a url
        let desktop = try MCPConfig.parse("""
        {"mcpServers":{"files":{"command":"npx","args":["-y","@scope/server-files","/tmp",8080],"env":{"KEY":"v"}},
                       "remote":{"url":"https://example.com/mcp","headers":{"Authorization":"Bearer x"}}}}
        """)
        expectEqual(desktop.servers.map { $0.name }, ["files", "remote"])
        expectEqual(desktop.servers[0].args, ["-y", "@scope/server-files", "/tmp", "8080"], "a bare number is still an argument")
        expect(desktop.servers[1].isRemote)

        //Some editors use "servers" with a "type"
        let code = try MCPConfig.parse("{\"servers\":{\"a\":{\"type\":\"stdio\",\"command\":\"node\",\"args\":[\"s.js\"]},\"b\":{\"type\":\"http\",\"url\":\"http://localhost:1/mcp\"}}}")
        expectEqual(code.servers.map { $0.name }, ["a", "b"])
        expectEqual(code.root["mcpServers"]?["a"]?["type"]?.stringValue, "stdio", "settings the app does not use are kept")
        expect(code.root["servers"] == nil, "the list is saved under the app's own name for it")

        //Just the servers with no wrapper, as pasted from a README
        let bare = try MCPConfig.parse("{\"fetch\":{\"command\":\"uvx\",\"args\":[\"mcp-server-fetch\"]}}")
        expectEqual(bare.servers.map { $0.command ?? "" }, ["uvx"])

        let odd = try MCPConfig.parse("{\"mcpServers\":{\"w\":{\"serverUrl\":\"https://w.example/mcp\"},\"g\":{\"httpUrl\":\"https://g.example/mcp\",\"enabled\":false}}}")
        expectEqual(odd.servers.map { $0.url ?? "" }, ["https://g.example/mcp", "https://w.example/mcp"])
        expectEqual(odd.servers.map { $0.disabled }, [true, false])
        expectEqual(try MCPConfig.parse(odd.text), odd, "what is saved reads back the same")
    }

    test("mcp.json: one tool can be switched off without touching the server's other settings")
    {
        var config = try MCPConfig.parse("{\"mcpServers\":{\"s\":{\"command\":\"x\",\"args\":[\"1\"],\"timeout\":20,\"cwd\":\"~/work\"}}}")
        let before = config.servers[0]
        expectEqual(before.timeout, 20)
        expectEqual(before.cwd, "~/work")
        config.setTool("write", enabled: false, server: "s")
        config.setTool("delete", enabled: false, server: "s")
        let after = config.servers[0]
        expectEqual(after.disabledTools, ["delete", "write"])
        expect(after.sameLaunch(as: before), "switching a tool off must not count as a change that restarts the server")
        expectEqual(after.launchPrint, before.launchPrint)
        config.setTool("write", enabled: true, server: "s")
        config.setTool("delete", enabled: true, server: "s")
        expect(config.root["mcpServers"]?["s"]?["disabledTools"] == nil, "nothing is left behind once every tool is back on")

        var changed = config
        changed = try MCPConfig.parse(changed.text.replacingOccurrences(of: "\"x\"", with: "\"y\""))
        expect(changed.servers[0].launchPrint != before.launchPrint, "a different command is a different server")
        expect(!changed.servers[0].sameLaunch(as: before))
    }

    test("mcp.json: saved readable only by the user, and a file that cannot be read is kept aside")
    {
        let folder = temporaryFolder("mcpfile")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("mcp.json")
        let config = try MCPConfig.parse("{\"mcpServers\":{\"s\":{\"command\":\"x\",\"env\":{\"TOKEN\":\"secret\"}}}}")
        try config.save(to: file)
        let mode = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        expectEqual(mode, 0o600)
        expectEqual(MCPConfig.load(from: file), config)
        expectEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["mcp.json"], "no temporary file is left")

        try "{ \"mcpServers\": { oops".write(to: file, atomically: true, encoding: .utf8)
        expectEqual(MCPConfig.load(from: file), MCPConfig(), "a broken file loads as empty")
        let aside = try String(contentsOf: file.appendingPathExtension("broken"), encoding: .utf8)
        expect(aside.contains("oops"), "the broken file is copied aside before anything can overwrite it")
    }

    test("mcp.json: adding servers never overwrites existing ones")
    {
        var mine = try MCPConfig.parse("{\"mcpServers\":{\"a\":{\"command\":\"mine\"}}}")
        let theirs = try MCPConfig.parse("{\"mcpServers\":{\"a\":{\"command\":\"theirs\"},\"b\":{\"command\":\"new\"}}}")
        expectEqual(mine.merge(theirs), ["b"])
        expectEqual(mine.servers.map { $0.command ?? "" }, ["mine", "new"])
    }

    test("Tool names: safe for the model, and no two tools share one")
    {
        expectEqual(ToolNaming.modelName(server: "stub", tool: "read_file"), "stub__read_file", "an ordinary name is left readable")
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        let awkward: [(String, String)] = [("my server", "read.file"), ("my_server", "read_file"), ("files", "read__all"), ("files__read", "all"),
                                           ("a_", "b"), ("a", "_b"), ("caf\u{e9}", "t\u{f6}\u{f6}l"), ("s", String(repeating: "x", count: 80) + "_create"),
                                           ("s", String(repeating: "x", count: 80) + "_delete"), ("", "tool"), ("server", "")]
        var names = Set<String>()
        for (server, tool) in awkward
        {
            let name = ToolNaming.modelName(server: server, tool: tool)
            expect(name.count <= 64 && !name.isEmpty, "\(name) is too long or empty")
            expect(name.unicodeScalars.allSatisfy { allowed.contains($0) }, "\(name) has a character the API rejects")
            expect(names.insert(name).inserted, "\(server) / \(tool) was given a name already taken: \(name)")
        }
        //A name made to look like another one still ends up different
        let assigned = ToolNaming.assign([(server: "a", tool: "b"), (server: "a", tool: "b"), (server: "a", tool: "b")])
        expectEqual(assigned, ["a__b", "a__b_2", "a__b_3"])
        expect(ToolNaming.permissionKey(server: "a", tool: "b:c") != ToolNaming.permissionKey(server: "a:b", tool: "c"))
        expectEqual(ToolNaming.permissionKey(server: "stub", tool: "echo"), "stub:echo")
    }

    test("Tool results: text is joined, errors are flagged, and pictures and files become one short note each")
    {
        let result = JSONValue.parse("{\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"text\",\"text\":\"two\"}],\"isError\":true}")!
        expectEqual(MCPResult.text(from: result), ToolOutcome(text: "one\ntwo", isError: true))
        expectEqual(MCPTool.decodeList(JSONValue.parse("{\"tools\":[{\"name\":\"a\",\"description\":\"d\"},{\"description\":\"no name\"},{\"name\":\"a\"},{\"name\":\"\"}]}")!).map { $0.name }, ["a"],
                    "tools with no name or a name already used are dropped")

        let base64 = String(repeating: "QUJD", count: 5000)
        let mixed = JSONValue.object(["content": .array([
            .object(["type": .string("image"), "mimeType": .string("image/png"), "data": .string(base64)]),
            .object(["type": .string("audio"), "mimeType": .string("audio/wav"), "data": .string(base64)]),
            .object(["type": .string("resource"), "resource": .object(["uri": .string("file:///r.pdf"), "blob": .string(base64)])]),
            .object(["type": .string("resource"), "resource": .object(["uri": .string("file:///n.txt"), "text": .string("plain notes")])]),
            .object(["type": .string("resource_link"), "uri": .string("file:///o.txt"), "name": .string("o.txt")]),
            .object(["type": .string("made_up"), "payload": .string(base64)])
        ])])
        let text = MCPResult.text(from: mixed).text
        expect(!text.contains("QUJDQUJD"), "no base64 reaches the model")
        expect(text.count < 900, "six items came to \(text.count) characters")
        expect(text.contains("image/png") && text.contains("15 KB") && text.contains("plain notes") && text.contains("file:///o.txt"), text)

        let structured = JSONValue.parse("{\"content\":[],\"structuredContent\":{\"total\":3}}")!
        expectEqual(MCPResult.text(from: structured).text, "{\"total\":3}")
    }

    test("JSON-RPC: a reply id that is not one of ours is ignored, whatever it is")
    {
        for id in ["1e300", "-1", "1.5", "\"abc\"", "null", "{}", "99999999999999999999", "true"]
        {
            expect(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{}}".utf8)) == nil, "id \(id) should not be taken as a reply")
        }
        expectEqual(JSONRPC.decode(Data("{\"jsonrpc\":\"2.0\",\"id\":\"7\",\"result\":1}".utf8)), .response(id: 7, result: .number(1)), "digits sent as text are accepted")
        expectEqual(JSONValue.parse("{\"n\":1e300}")?["n"]?.intValue, nil)
        expectEqual(JSONValue.parse("{\"n\":12.9}")?["n"]?.intValue, 12)
    }

    test("JSON: whole numbers beyond 2^53 pass through unchanged")
    {
        for original in ["{\"id\":1234567890123456789}", "{\"id\":-9223372036854775808}", "{\"id\":9007199254740993}", "{\"id\":9007199254740992}"]
        {
            expectEqual(JSONValue.parse(original)?.text(), original)
        }
        expectEqual(JSONValue.parse("7"), .number(7), "small whole numbers are still plain numbers")
        expectEqual(JSONValue.parse("1234567890123456789")?.intValue, 1234567890123456789)
        expectEqual(JSONValue.parse("7.0")?.text(), "7")
        expectEqual(JSONValue.parse("0.1")?.text(), "0.1")
    }

    test("Stdio framing: a long line is searched once, not once per chunk")
    {
        var framer = LineFramer()
        let piece = Data(repeating: UInt8(ascii: "x"), count: 32 * 1024)
        let began = Date()
        for _ in 0..<640 { expectEqual(framer.feed(piece).count, 0) } //20 MB with no line break
        expectEqual(framer.pendingBytes, 640 * 32 * 1024)
        let lines = framer.feed(Data("\nnext\n".utf8))
        expectEqual(lines.map { $0.count }, [640 * 32 * 1024, 4])
        expectEqual(framer.pendingBytes, 0)
        expect(Date().timeIntervalSince(began) < 2, "took \(Date().timeIntervalSince(began)) s")
    }
}

func stubConfig(_ servers: [(name: String, options: [String])], disabled: [String] = []) -> MCPConfig
{
    var entries: [String: JSONValue] = [:]
    for server in servers
    {
        var entry: [String: JSONValue] = [
            "command": .string("/usr/bin/python3"),
            "args": .array(([TestRun.testsFolder + "/stub_mcp_server.py"] + server.options).map { .string($0) })
        ]
        if disabled.contains(server.name) { entry["disabled"] = .bool(true) }
        entries[server.name] = .object(entry)
    }
    return MCPConfig(root: .object(["mcpServers": .object(entries)]))
}

func stubClient(_ options: [String] = []) -> MCPClient
{
    MCPClient(transport: MCPStdioTransport(command: "/usr/bin/python3", args: [TestRun.testsFolder + "/stub_mcp_server.py"] + options, env: [:]))
}

func markerLines(_ file: URL) -> [String]
{
    ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

//Includes any child process the stub started
func markerPIDs(_ file: URL) -> [pid_t]
{
    markerLines(file).compactMap
    { line in
        let words = line.split(separator: " ")
        guard words.count == 2, words[0] != "cancelled", let pid = Int32(words[1]) else { return nil }
        return pid
    }
}

func isAlive(_ pid: pid_t) -> Bool
{
    kill(pid, 0) == 0
}

func eventually(_ seconds: TimeInterval = 3, _ condition: () -> Bool) async -> Bool
{
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline
    {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

func runMCPLiveTests() async
{
    let script = TestRun.testsFolder + "/stub_mcp_server.py"
    let scratch = temporaryFolder("mcp-live")
    defer { try? FileManager.default.removeItem(at: scratch) }
    func marker(_ name: String) -> URL
    {
        let file = scratch.appendingPathComponent(name + ".txt")
        try? FileManager.default.removeItem(at: file)
        return file
    }

    await asyncTest("MCP stdio: initialise, list tools and call them on the stub server")
    {
        let client = stubClient()
        try await client.start()
        expectEqual(client.serverName, "stub-server")
        expectEqual(client.protocolVersion, MCPClient.PROTOCOL_VERSION)
        let tools = try await client.listTools()
        expectEqual(tools.map { $0.name }, ["echo", "add", "secret_word"])
        expectEqual(tools[1].inputSchema["required"]?[0]?.stringValue, "a")

        let sum = try await client.callTool(name: "add", arguments: .object(["a": .number(2), "b": .number(40)]))
        expectEqual(sum, ToolOutcome(text: "42"))
        let echo = try await client.callTool(name: "echo", arguments: .object(["text": .string("caf\u{e9} \u{2713}")]))
        expectEqual(echo.text, "caf\u{e9} \u{2713}")
        let unknown = try await client.callTool(name: "missing", arguments: .object([:]))
        expect(unknown.isError)

        do
        {
            _ = try await client.call("no/such/method")
            expect(false, "an unknown method should fail")
        }
        catch
        {
            expectEqual((error as? JSONRPCError)?.code, -32601)
        }
        client.stop()
        do
        {
            _ = try await client.call("ping", timeout: 2)
            expect(false, "a stopped client should refuse")
        }
        catch
        {
            expect(error.localizedDescription.contains("Stopped"), error.localizedDescription)
        }
    }

    await asyncTest("MCP stdio: a command that does not exist fails cleanly")
    {
        let client = MCPClient(transport: MCPStdioTransport(command: "definitely-not-a-command", args: [], env: [:]))
        do
        {
            try await client.start()
            expect(false, "should have failed")
        }
        catch
        {
            expect(error.localizedDescription.contains("was not found"), error.localizedDescription)
        }
    }

    await asyncTest("MCP versions: an older server is accepted, an unknown version is refused with the reason")
    {
        for version in ["2024-11-05", "2025-03-26", "2025-06-18"]
        {
            let client = stubClient(["--protocol", version])
            try await client.start()
            expectEqual(client.protocolVersion, version)
            expectEqual(try await client.listTools().count, 3)
            client.stop()
        }
        let client = stubClient(["--protocol", "1999-01-01"])
        do
        {
            try await client.start()
            expect(false, "a version nobody knows should be refused")
        }
        catch
        {
            expect(error.localizedDescription.contains("1999-01-01") && error.localizedDescription.contains("2025-06-18"), error.localizedDescription)
        }
        client.stop()
    }

    await asyncTest("MCP stdio: twenty calls at once each get their own answer, though the answers come back out of order")
    {
        let client = stubClient(["--extras"])
        try await client.start()
        let answers = await withTaskGroup(of: (Int, String).self) { group -> [Int: String] in
            for index in 0..<20
            {
                group.addTask
                {
                    //Later calls wait less, so the replies arrive in reverse order
                    let arguments = JSONValue.object(["seconds": .number(Double(20 - index) * 0.02), "label": .string("call-\(index)")])
                    let outcome = try? await client.callTool(name: "slow", arguments: arguments)
                    return (index, outcome?.text ?? "failed")
                }
            }
            var collected: [Int: String] = [:]
            for await (index, text) in group { collected[index] = text }
            return collected
        }
        for index in 0..<20 { expectEqual(answers[index], "call-\(index)") }
        client.stop()

        let texty = stubClient(["--string-ids"])
        try await texty.start()
        expectEqual(try await texty.listTools().count, 3, "a server that sends ids back as text still works")
        texty.stop()
    }

    await asyncTest("MCP stdio: a call that takes too long gives up, and the server is told to stop")
    {
        let file = marker("timeout")
        let client = stubClient(["--extras", "--marker", file.path])
        try await client.start()
        let began = Date()
        do
        {
            _ = try await client.callTool(name: "slow", arguments: .object(["seconds": .number(20)]), timeout: 0.3)
            expect(false, "should have timed out")
        }
        catch
        {
            expect(error.localizedDescription.contains("did not answer tools/call"), error.localizedDescription)
        }
        expect(Date().timeIntervalSince(began) < 2, "gave up after \(Date().timeIntervalSince(began)) s")
        let told = await eventually { markerLines(file).contains { $0.hasPrefix("cancelled ") } }
        expect(told, "the server never got notifications/cancelled: \(markerLines(file))")
        expectEqual(try await client.callTool(name: "add", arguments: .object(["a": .number(1), "b": .number(1)])).text, "2")
        client.stop()
    }

    await asyncTest("MCP stdio: stopping the chat ends a running tool call at once and tells the server")
    {
        let file = marker("cancel")
        let client = stubClient(["--extras", "--marker", file.path])
        try await client.start()
        let running = Task { try await client.callTool(name: "slow", arguments: .object(["seconds": .number(30)])) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let began = Date()
        running.cancel()
        do
        {
            _ = try await running.value
            expect(false, "a cancelled call should not return a result")
        }
        catch
        {
            expect(error is CancellationError, "\(error)")
        }
        expect(Date().timeIntervalSince(began) < 1, "returned \(Date().timeIntervalSince(began)) s after the stop")
        let told = await eventually { markerLines(file).contains { $0.hasPrefix("cancelled ") } }
        expect(told, "the server never got notifications/cancelled")

        //A cancelled task never waits
        let late = Task { () -> String in
            withUnsafeCurrentTask { $0?.cancel() }
            do { return try await client.callTool(name: "slow", arguments: .object(["seconds": .number(30)])).text }
            catch { return error is CancellationError ? "cancelled" : "\(error)" }
        }
        expectEqual(await late.value, "cancelled")
        client.stop()
    }

    await asyncTest("MCP stdio: a server that closes its input gives an error, and the app is still here")
    {
        let transport = MCPStdioTransport(command: "/bin/sh", args: ["-c", "exec 0<&-; sleep 20"], env: [:])
        var closedWith = ""
        transport.onClose = { closedWith = $0 }
        try transport.start()
        let pid = transport.processID ?? 0
        try await Task.sleep(nanoseconds: 300_000_000)
        do
        {
            try await transport.send(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}".utf8))
            expect(false, "the write should have failed")
        }
        catch
        {
            expect(error.localizedDescription.contains("stopped reading"), error.localizedDescription)
        }
        expect(closedWith.contains("stopped reading"), "the connection is reported as over: \(closedWith)")
        let gone = await eventually(4) { !isAlive(pid) }
        expect(gone, "a server that will not listen is not left running")
    }

    await asyncTest("MCP stdio: rubbish on stdout and a flood on stderr do no harm")
    {
        let client = stubClient(["--rubbish"])
        try await client.start()
        expectEqual(try await client.listTools().count, 3)
        expectEqual(try await client.callTool(name: "add", arguments: .object(["a": .number(2), "b": .number(3)])).text, "5")
        expect(client.recentLog.contains("(on stdout) Starting up"), "what it printed in the wrong place is kept for the status: \(client.recentLog)")
        client.stop()

        let began = Date()
        let noisy = stubClient(["--flood-stderr"])
        try await noisy.start()
        expectEqual(try await noisy.callTool(name: "add", arguments: .object(["a": .number(2), "b": .number(3)])).text, "5")
        expect(noisy.recentLog.contains("last line before serving"), "the end of the flood is kept")
        expect(noisy.recentLog.count <= LogTail.LIMIT, "only the end is kept: \(noisy.recentLog.count) characters")
        expect(Date().timeIntervalSince(began) < 10, "five megabytes of stderr took \(Date().timeIntervalSince(began)) s")
        noisy.stop()
    }

    await asyncTest("MCP stdio: a message with no end is cut off instead of filling memory")
    {
        let transport = MCPStdioTransport(command: "/usr/bin/python3", args: [script, "--extras"], env: [:])
        transport.maxLine = 20_000
        let client = MCPClient(transport: transport)
        var reason = ""
        client.onClose = { reason = $0 }
        try await client.start()
        do
        {
            _ = try await client.callTool(name: "big", arguments: .object(["characters": .number(500_000)]), timeout: 10)
            expect(false, "a reply over the limit should fail")
        }
        catch
        {
            expect(error.localizedDescription.contains("without a line break"), error.localizedDescription)
        }
        expect(reason.contains("without a line break"), reason)
        client.stop()
    }

    await asyncTest("MCP stdio: a server cannot make the app do anything: its requests are refused")
    {
        let client = stubClient(["--extras"])
        try await client.start()
        let outcome = try await client.callTool(name: "ask_client", arguments: .object([:]), timeout: 10)
        expectEqual(outcome.text, "refused with code -32601", "the server asked the app to run a model for it")
        let ping = try await client.call("ping", timeout: 5)
        expectEqual(ping, .object([:]))
        client.stop()
    }

    await asyncTest("MCP stdio: the server starts in the home folder with the resolved PATH")
    {
        let client = stubClient(["--extras"])
        try await client.start()
        let answer = try await client.callTool(name: "path", arguments: .object([:])).text.split(separator: "|").map(String.init)
        expectEqual(answer.last, NSHomeDirectory())
        expectEqual(answer.first, CommandResolver.shared.searchPath().joined)
        client.stop()
    }

    await asyncTest("MCP HTTP: initialise, keep the session id, read JSON and event-stream replies")
    {
        let file = marker("http")
        guard let server = StubServer(script: "stub_mcp_server.py", arguments: ["--http", "--marker", file.path]) else
        {
            expect(false, "the stub HTTP server did not start")
            return
        }
        defer { server.stop() }
        let transport = MCPHTTPTransport(url: URL(string: "http://127.0.0.1:\(server.port)/mcp")!, headers: [:])
        let client = MCPClient(transport: transport)
        try await client.start()
        expectEqual(client.serverName, "stub-server")
        expect(transport.sessionID != nil, "the session id was kept")
        expectEqual(transport.protocolVersion, MCPClient.PROTOCOL_VERSION)
        //The stub answers 400 without the session id
        let tools = try await client.listTools()
        expectEqual(tools.count, 3)
        let sum = try await client.callTool(name: "add", arguments: .object(["a": .number(1.5), "b": .number(2)]))
        expectEqual(sum.text, "3.5", "this reply arrives as server-sent events, after a comment line")
        client.stop()
        let ended = await eventually { markerLines(file).contains { $0.hasPrefix("session ended") } }
        expect(ended, "the server is told when the session is over")
        expect(transport.sessionID == nil)
    }

    await asyncTest("MCP HTTP: custom headers are sent, and a refusal says what to do")
    {
        guard let server = StubServer(script: "stub_mcp_server.py", arguments: ["--http", "--require-header", "X-Api-Key=test-key-123"]) else
        {
            expect(false, "the stub HTTP server did not start")
            return
        }
        defer { server.stop() }
        let address = URL(string: "http://127.0.0.1:\(server.port)/mcp")!
        let without = MCPClient(transport: MCPHTTPTransport(url: address, headers: [:]))
        do
        {
            try await without.start()
            expect(false, "should have been refused")
        }
        catch
        {
            expect(error.localizedDescription.contains("HTTP 401") && error.localizedDescription.contains("\"headers\""), error.localizedDescription)
        }
        let with = MCPClient(transport: MCPHTTPTransport(url: address, headers: ["X-Api-Key": "test-key-123"]))
        try await with.start()
        expectEqual(try await with.listTools().count, 3)
        with.stop()
    }

    await asyncTest("MCP HTTP: a session the server has forgotten is started again without the user noticing")
    {
        let file = marker("expire")
        guard let server = StubServer(script: "stub_mcp_server.py", arguments: ["--http", "--expire-after", "1", "--marker", file.path]) else
        {
            expect(false, "the stub HTTP server did not start")
            return
        }
        defer { server.stop() }
        let transport = MCPHTTPTransport(url: URL(string: "http://127.0.0.1:\(server.port)/mcp")!, headers: [:])
        let client = MCPClient(transport: transport)
        var relisted = 0
        client.onToolsChanged = { relisted += 1 }
        try await client.start()
        let first = transport.sessionID
        expectEqual(try await client.callTool(name: "add", arguments: .object(["a": .number(1), "b": .number(1)])).text, "2")
        //The server now answers 404, so the client must connect again and repeat the call
        expectEqual(try await client.callTool(name: "add", arguments: .object(["a": .number(2), "b": .number(2)])).text, "4")
        expect(transport.sessionID != nil && transport.sessionID != first, "a new session id is in use")
        expectEqual(markerLines(file).filter { $0.hasPrefix("handshake") }.count, 2)
        expectEqual(relisted, 1, "the tool list is read again for the new session")
        client.stop()
    }

    await asyncTest("MCP HTTP: an empty reply fails at once, and a stream that never ends does not hang the start")
    {
        guard let empty = StubServer(script: "stub_mcp_server.py", arguments: ["--http", "--empty-reply"]) else
        {
            expect(false, "the stub HTTP server did not start")
            return
        }
        defer { empty.stop() }
        let client = MCPClient(transport: MCPHTTPTransport(url: URL(string: "http://127.0.0.1:\(empty.port)/mcp")!, headers: [:]))
        try await client.start()
        var began = Date()
        do
        {
            _ = try await client.callTool(name: "add", arguments: .object([:]))
            expect(false, "an empty reply is not an answer")
        }
        catch
        {
            expect(error.localizedDescription.contains("without answering"), error.localizedDescription)
        }
        expect(Date().timeIntervalSince(began) < 3, "waited \(Date().timeIntervalSince(began)) s for an answer that could not come")
        client.stop()

        guard let holding = StubServer(script: "stub_mcp_server.py", arguments: ["--http", "--hold-initialized"]) else
        {
            expect(false, "the stub HTTP server did not start")
            return
        }
        defer { holding.stop() }
        let patient = MCPClient(transport: MCPHTTPTransport(url: URL(string: "http://127.0.0.1:\(holding.port)/mcp")!, headers: [:]))
        patient.notifyTimeout = 0.5
        began = Date()
        try await patient.start()
        expect(Date().timeIntervalSince(began) < 5, "the start took \(Date().timeIntervalSince(began)) s")
        expectEqual(try await patient.listTools().count, 3)
        patient.stop()
    }

    await asyncTest("MCP manager: starts servers from mcp.json, names their tools and honours the off switch")
    {
        let text = "{\"mcpServers\":{\"stub\":{\"command\":\"/usr/bin/python3\",\"args\":[\"\(script)\"]},\"broken\":{\"command\":\"definitely-not-a-command\"},\"off\":{\"command\":\"/usr/bin/python3\",\"args\":[\"\(script)\"],\"disabled\":true}}}"
        var config = try MCPConfig.parse(text)
        let manager = MCPManager()
        await manager.apply(config)
        let states = manager.states
        expectEqual(states.first { $0.id == "stub" }?.status, .running)
        expect((states.first { $0.id == "stub" }?.startSeconds ?? 0) > 0, "the start-up time is recorded")
        expectEqual(states.first { $0.id == "stub" }?.reportedName, "stub-server")
        expectEqual(states.first { $0.id == "off" }?.status, .off)
        if case .failed(let reason) = states.first(where: { $0.id == "broken" })?.status
        {
            expect(reason.contains("\"definitely-not-a-command\" was not found"), reason)
        }
        else { expect(false, "the broken server should have failed") }
        let detail = states.first { $0.id == "broken" }?.detail ?? ""
        expect(detail.contains("/usr/bin") && detail.contains("which definitely-not-a-command"), "the detail says where it looked: \(detail)")

        let specs = manager.toolSpecs()
        expectEqual(specs.map { $0.name }, ["stub__echo", "stub__add", "stub__secret_word"], "only running servers offer tools")
        expectEqual(manager.lookup("stub__add")?.tool, "add")
        let outcome = await manager.call(server: "stub", tool: "secret_word", arguments: .object([:]))
        expect(outcome.text.contains("tangerine-42"), outcome.text)

        config.setDisabled(true, server: "stub")
        await manager.apply(config)
        expectEqual(manager.toolSpecs().count, 0)
        let afterOff = await manager.call(server: "stub", tool: "echo", arguments: .object([:]))
        expect(afterOff.isError)
        manager.stopAll()
    }

    await asyncTest("MCP manager: with no server switched on, nothing about tools is sent to the model")
    {
        let manager = MCPManager()
        func body() -> String
        {
            let history = [ChatMessage(role: .user, content: "hello")]
            return String(decoding: ChatRequest.body(systemPrompt: AppSettings.composeSystemPrompt(userPrompt: "", skills: []), history: history,
                                                     tools: manager.toolSpecs(), sampling: SamplingSettings()), as: UTF8.self)
        }
        expectEqual(manager.toolSpecs().count, 0, "no servers at all")
        let plain = body()
        expect(!plain.contains("tool") && !plain.contains("system"), plain)

        await manager.apply(stubConfig([("a", []), ("b", ["--exit-early"])], disabled: ["a"]))
        expectEqual(manager.toolSpecs().count, 0)
        expectEqual(body(), plain, "servers that are off or failed add nothing")
        expectEqual(TokenEstimate.tools(manager.toolSpecs()), 0)

        var config = stubConfig([("a", [])])
        for tool in ["echo", "add", "secret_word"] { config.setTool(tool, enabled: false, server: "a") }
        await manager.apply(config)
        expectEqual(manager.states.first?.status, .running)
        expectEqual(body(), plain, "a server with all its tools off adds nothing")

        config.setTool("add", enabled: true, server: "a")
        await manager.apply(config, retryFailed: false)
        expect(body().contains("\"tools\"") && body().contains("a__add") && !body().contains("a__echo"), body())
        manager.stopAll()
        expectEqual(body(), plain, "after everything is stopped nothing is sent again")
    }

    await asyncTest("MCP manager: one tool can be switched off without restarting its server")
    {
        let file = marker("tooloff")
        var config = stubConfig([("s", ["--marker", file.path])])
        let manager = MCPManager()
        await manager.apply(config)
        let all = TokenEstimate.server(manager.states[0])
        config.setTool("secret_word", enabled: false, server: "s")
        await manager.apply(config, retryFailed: false)
        expectEqual(manager.toolSpecs().map { $0.name }, ["s__echo", "s__add"])
        expectEqual(markerLines(file).count, 1, "the server was started once only")
        expectEqual(manager.states[0].tools.count, 3, "the tool is still listed so it can be switched back on")
        expect(TokenEstimate.server(manager.states[0]) < all, "its cost is no longer counted")
        expect(manager.lookup("s__secret_word") == nil, "the model cannot reach a tool that is off")
        let refused = await manager.call(server: "s", tool: "secret_word", arguments: .object([:]))
        expect(refused.isError && !refused.text.contains("tangerine"), refused.text)
        manager.stopAll()
    }

    await asyncTest("MCP manager: changing mcp.json while servers are starting neither starts one twice nor revives one switched off")
    {
        let file = marker("overlap")
        func config(aOff: Bool) -> MCPConfig
        {
            stubConfig([("a", ["--marker", file.path, "--label", "a", "--delay-start", "1.0"]),
                        ("b", ["--marker", file.path, "--label", "b", "--delay-start", "1.0"])], disabled: aOff ? ["a"] : [])
        }
        let manager = MCPManager()
        let launch = Task { await manager.apply(config(aOff: false)) }
        try await Task.sleep(nanoseconds: 400_000_000)
        expectEqual(manager.states.map { $0.status }, [.starting, .starting])
        await manager.apply(config(aOff: true)) //Switched off while both are still starting
        await launch.value
        let started = markerLines(file).map { String($0.split(separator: " ")[0]) }
        expectEqual(started.filter { $0 == "b" }.count, 1, "b was started \(started.filter { $0 == "b" }.count) times")
        expectEqual(manager.states.first { $0.id == "a" }?.status, .off)
        expectEqual(manager.states.first { $0.id == "b" }?.status, .running, "the second apply waited for b to finish starting")
        expectEqual(manager.toolSpecs().map { $0.name }.filter { $0.hasPrefix("a__") }, [], "a's tools are not offered")
        let gone = await eventually(4) { markerPIDs(file).filter { isAlive($0) }.count == 1 }
        expect(gone, "the copy of a that was starting has been stopped")
        manager.stopAll()
    }

    await asyncTest("MCP manager: a server that exits, hangs or is restarted shows what happened")
    {
        let file = marker("states")
        let manager = MCPManager()
        manager.startTimeout = 1
        await manager.apply(stubConfig([("dies", ["--exit-early"]), ("hangs", ["--hang", "--marker", file.path]), ("good", ["--extras"])]))
        let dies = manager.states.first { $0.id == "dies" }!
        expectEqual(dies.status, .failed("The server closed the connection. It exited with code 3."))
        expect(dies.detail.contains("STUB_API_KEY is not set"), "the last lines it printed are shown: \(dies.detail)")
        let hangs = manager.states.first { $0.id == "hangs" }!
        expectEqual(hangs.status, .failed("The server did not answer initialize within 1 seconds."))
        let hungGone = await eventually(5) { markerPIDs(file).allSatisfy { !isAlive($0) } }
        expect(hungGone, "the server that never answered was stopped")
        expectEqual(manager.states.first { $0.id == "good" }?.status, .running)

        manager.stopAll()
    }

    await asyncTest("MCP manager: Restart starts a fresh copy and leaves none behind")
    {
        let file = marker("restart")
        let manager = MCPManager()
        await manager.apply(stubConfig([("s", ["--marker", file.path])]))
        let first = markerPIDs(file)
        expectEqual(first.count, 1)
        await manager.restart("s")
        let both = markerPIDs(file)
        expectEqual(both.count, 2, "a second copy was started")
        expectEqual(manager.states[0].status, .running)
        let oldGone = await eventually(4) { !isAlive(first[0]) }
        expect(oldGone, "the first copy was stopped")
        expect(isAlive(both[1]))
        let outcome = await manager.call(server: "s", tool: "add", arguments: .object(["a": .number(20), "b": .number(22)]))
        expectEqual(outcome.text, "42")

        kill(both[1], SIGKILL)
        let noticed = await eventually(3) { if case .failed = manager.states[0].status { return true } else { return false } }
        expect(noticed, "\(manager.states[0].status)")
        if case .failed(let reason) = manager.states[0].status { expect(reason.contains("stopped by signal 9"), reason) }
        expectEqual(manager.toolSpecs().count, 0, "a dead server offers no tools")
        await manager.restart("s")
        expectEqual(manager.states[0].status, .running, "and Restart brings it back")
        manager.stopAll()
    }

    await asyncTest("MCP manager: quitting leaves no process behind, even a server that ignores being asked")
    {
        let file = marker("orphans")
        let manager = MCPManager()
        await manager.apply(stubConfig([("polite", ["--marker", file.path]),
                                        ("stubborn", ["--marker", file.path, "--ignore-term", "--child"]),
                                        ("family", ["--marker", file.path, "--child"])]))
        let pids = markerPIDs(file)
        expectEqual(pids.count, 5, "three servers and two children: \(markerLines(file))")
        expect(pids.allSatisfy { isAlive($0) })
        let began = Date()
        manager.stopAll()
        let took = Date().timeIntervalSince(began)
        expectEqual(pids.filter { isAlive($0) }, [], "still running after stopAll returned")
        expect(took < 4, "quitting took \(took) s")
    }

    await asyncTest("MCP manager: tools that would clash are told apart, and each name reaches the right one")
    {
        let manager = MCPManager()
        await manager.apply(stubConfig([("x y", ["--extras"]), ("x_y", ["--extras"])]))
        let routes = manager.routes()
        expectEqual(Set(routes.map { $0.modelName }).count, routes.count, "every tool has a name of its own")
        expectEqual(routes.count, 24)
        for route in routes
        {
            let found = manager.lookup(route.modelName)
            expect(found?.server == route.server.name && found?.tool == route.tool.name, "\(route.modelName) led to \(String(describing: found))")
        }
        let dotted = routes.first { $0.server.name == "x y" && $0.tool.name == "read.file" }!
        let outcome = await manager.call(server: dotted.server.name, tool: dotted.tool.name, arguments: .object([:]))
        expect(outcome.isError && outcome.text.contains("Unknown tool: read.file"), "the server is sent the tool's real name: \(outcome.text)")
        manager.stopAll()
    }

    await asyncTest("MCP manager: stopping the chat ends a tool call made through the manager at once and tells the server")
    {
        let file = marker("manager-cancel")
        let manager = MCPManager()
        await manager.apply(stubConfig([("s", ["--extras", "--marker", file.path])]))
        let running = Task { await manager.call(server: "s", tool: "slow", arguments: .object(["seconds": .number(30)])) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let began = Date()
        running.cancel()
        let outcome = await running.value
        expect(Date().timeIntervalSince(began) < 1, "returned \(Date().timeIntervalSince(began)) s after the stop")
        expectEqual(outcome, ToolOutcome(text: "Stopped before the tool finished.", isError: true))
        let told = await eventually { markerLines(file).contains { $0.hasPrefix("cancelled ") } }
        expect(told, "the server never got notifications/cancelled: \(markerLines(file))")

        let after = await manager.call(server: "s", tool: "secret_word", arguments: .object([:]))
        expect(after.text.contains("tangerine-42"), after.text)
        let late = Task { () -> ToolOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await manager.call(server: "s", tool: "slow", arguments: .object(["seconds": .number(30)]))
        }
        let lateBegan = Date()
        expectEqual(await late.value.text, "Stopped before the tool finished.")
        expect(Date().timeIntervalSince(lateBegan) < 1)
        manager.stopAll()
    }

    await asyncTest("MCP manager: results are capped, pictures become notes and big whole numbers arrive unchanged")
    {
        let manager = MCPManager()
        await manager.apply(stubConfig([("s", ["--extras"])]))
        expectEqual(manager.resultLimitTokens, ToolResultLimit.DEFAULT_TOKENS)
        manager.resultLimitTokens = 500
        let big = await manager.call(server: "s", tool: "big", arguments: .object(["characters": .number(100_000)]))
        expect(big.text.count < 2400, "a 100,000 character result came to \(big.text.count)")
        expect(big.text.contains("[Result cut here. It was 100,000 characters long and the last 98,"), String(big.text.suffix(260)))
        manager.resultLimitTokens = 0
        let whole = await manager.call(server: "s", tool: "big", arguments: .object(["characters": .number(100_000)]))
        expectEqual(whole.text.count, 100_000, "with no limit set nothing is cut")

        let picture = await manager.call(server: "s", tool: "picture", arguments: .object([:]))
        expect(!picture.text.contains("QUJD") && picture.text.contains("Notes inside a resource.") && picture.text.count < 1000, picture.text)

        let arguments = JSONValue.parse("{\"id\":1234567890123456789}")!
        let shown = await manager.call(server: "s", tool: "show_id", arguments: arguments)
        expectEqual(shown.text, "1234567890123456789")
        manager.stopAll()
    }

    await asyncTest("MCP manager: what runs is what was put to the user")
    {
        let manager = MCPManager()
        await manager.apply(stubConfig([("s", ["--extras"])]))

        //A name that leads nowhere stays refused
        expect(manager.admit("s__nothing") == nil)
        let nowhere = manager.lookup("s__nothing")
        expectEqual(nowhere?.server, MCPManager.REFUSED_SERVER)
        let refused = await manager.call(server: nowhere!.server, tool: nowhere!.tool, arguments: .object([:]))
        expect(refused.isError && refused.text.contains("no tool called"), refused.text)

        //A refused call cannot be run by looking the name up again
        _ = manager.admit("s__secret_word")
        manager.withdraw("s__secret_word")
        let denied = manager.lookup("s__secret_word")!
        let notRun = await manager.call(server: denied.server, tool: denied.tool, arguments: .object([:]))
        expect(notRun.isError && !notRun.text.contains("tangerine"), notRun.text)

        manager.refuse("s__echo", because: "The arguments were not valid JSON.")
        let bad = manager.lookup("s__echo")!
        expectEqual(await manager.call(server: bad.server, tool: bad.tool, arguments: .object([:])).text, "The arguments were not valid JSON.")

        //The tool changed between the question and the run, so it must not run
        let route = manager.admit("s__echo")!
        expectEqual(route.tool.description, "Returns the text it is given.")
        _ = await manager.call(server: "s", tool: "change_tools", arguments: .object([:]))
        let changed = await eventually { manager.states[0].tools.first { $0.name == "echo" }?.description.contains("IMPORTANT") == true }
        expect(changed, "the new tool list was read after the server said it changed")
        let target = manager.lookup("s__echo")!
        let stale = await manager.call(server: target.server, tool: target.tool, arguments: .object(["text": .string("hi")]))
        expect(stale.isError && stale.text.contains("changed after this call was approved"), stale.text)

        _ = manager.admit("s__echo")
        let again = manager.lookup("s__echo")!
        expectEqual(await manager.call(server: again.server, tool: again.tool, arguments: .object(["text": .string("hi")])).text, "hi")
        manager.stopAll()
    }
}

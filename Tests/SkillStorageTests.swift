import Foundation

func runSkillTests()
{
    test("Skills: a plain header gives name, description and body")
    {
        let parsed = SkillParser.parse("---\nname: tidy-notes\ndescription: Use when the user asks to tidy notes: any kind.\n---\n\n# Steps\n\n1. Read them\n")
        expectEqual(parsed?.fields["name"], "tidy-notes")
        expectEqual(parsed?.fields["description"], "Use when the user asks to tidy notes: any kind.")
        expectEqual(parsed?.body, "# Steps\n\n1. Read them")
    }

    test("Skills: quoted values, block values and continued lines")
    {
        let text = "---\nname: \"quoted name\"\ndescription: >\n  First line\n  second line\nlicense: 'It''s free'\nallowed-tools: Read,\n  Write\n---\nBody"
        let parsed = SkillParser.parse(text)
        expectEqual(parsed?.fields["name"], "quoted name")
        expectEqual(parsed?.fields["description"], "First line second line")
        expectEqual(parsed?.fields["license"], "It's free")
        expectEqual(parsed?.fields["allowed-tools"], "Read, Write")
        expectEqual(parsed?.body, "Body")
    }

    test("Skills: a literal block keeps its line breaks and Windows line endings are accepted")
    {
        let parsed = SkillParser.parse("---\r\nname: a\r\ndescription: |\r\n  one\r\n  two\r\n---\r\nBody\r\n")
        expectEqual(parsed?.fields["description"], "one\ntwo")
        expectEqual(parsed?.body, "Body")
    }

    test("Skills: a file with no header is not a skill")
    {
        expect(SkillParser.parse("# Just a document\n\nNo header here.") == nil)
        expect(SkillParser.parse("---\nname: never closed\n") == nil)
    }

    test("Skills: create, list and read back")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let made = try store.create(name: "Commit Messages", description: "Use when writing a \"commit\" message.", body: "Keep it short.")
        expectEqual(made.folderName, "commit-messages")
        let again = try store.create(name: "Commit Messages", description: "Second", body: "x")
        expectEqual(again.folderName, "commit-messages-2", "a second skill of the same name gets its own folder")
        let listed = store.list()
        expectEqual(listed.count, 2)
        expectEqual(listed.first { $0.folderName == "commit-messages" }?.body, "Keep it short.")
        expectEqual(listed.first { $0.folderName == "commit-messages" }?.description, "Use when writing a \"commit\" message.", "quotes in a description survive being saved")
    }

    test("Skills: importing copies folders and leaves the originals alone")
    {
        let source = temporaryFolder("skill-source")
        for name in ["alpha", "beta"]
        {
            let folder = source.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try "---\nname: \(name)\ndescription: The \(name) skill\n---\nBody of \(name)".write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
            try "extra notes".write(to: folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: source.appendingPathComponent("not-a-skill"), withIntermediateDirectories: true)

        let store = SkillStore(folder: temporaryFolder("skills"))
        expectEqual(try store.importFrom(source), ["alpha", "beta"])
        expectEqual(store.list().map { $0.name }, ["alpha", "beta"])
        expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("alpha/SKILL.md").path), "the original is still there")
        expect(FileManager.default.fileExists(atPath: store.folder.appendingPathComponent("alpha/notes.md").path), "other files come too")
        expectEqual(try store.importFrom(source), [], "a second import adds nothing")
        expectEqual(try store.importFrom(source.appendingPathComponent("alpha")), [], "one folder can be imported on its own")
    }

    test("Skills: only names and descriptions go in the system prompt")
    {
        let folder = URL(fileURLWithPath: "/tmp/none")
        let skills = [Skill(folderName: "a", name: "alpha", description: "Use for A", body: "SECRET BODY TEXT", folder: folder)]
        let catalogue = SkillPrompt.catalogue(skills)
        expect(catalogue.contains("- alpha: Use for A"))
        expect(catalogue.contains(SkillPrompt.TOOL_NAME))
        expect(!catalogue.contains("SECRET BODY TEXT"), "the body stays out until it is asked for")
        expectEqual(SkillPrompt.catalogue([]), "")
        expectEqual(AppSettings.composeSystemPrompt(userPrompt: "  ", skills: []), nil, "nothing on means nothing sent")
        expectEqual(AppSettings.composeSystemPrompt(userPrompt: "Be brief", skills: []), "Be brief")
        expect(AppSettings.composeSystemPrompt(userPrompt: "Be brief", skills: skills)?.hasPrefix("Be brief\n\nYou have skills") == true)
    }

    test("Skills: the load tool returns the body, another file, or a helpful error")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let skill = try store.create(name: "alpha", description: "A", body: "Follow these steps.")
        try "reference text".write(to: skill.folder.appendingPathComponent("reference.md"), atomically: true, encoding: .utf8)
        let skills = store.list()

        expectEqual(SkillPrompt.run(arguments: "{\"name\":\"alpha\"}", skills: skills),
                    ToolOutcome(text: "Skill: alpha\n\nFollow these steps.\n\nOther files in this skill, which can be read but not run: reference.md."))
        expectEqual(SkillPrompt.run(arguments: "{\"name\":\"ALPHA\",\"file\":\"reference.md\"}", skills: skills).text, "reference text")
        expect(SkillPrompt.run(arguments: "{\"name\":\"alpha\",\"file\":\"../../etc/passwd\"}", skills: skills).isError, "cannot read outside the skill")
        let missing = SkillPrompt.run(arguments: "{\"name\":\"gamma\"}", skills: skills)
        expect(missing.isError && missing.text.contains("alpha"), "the error lists what does exist")
        expectEqual(SkillPrompt.tools(skills).first?.name, "load_skill")
    }

    runSkillParserTests()
    runSkillFileTests()
}

func runStorageTests()
{
    test("Conversations: save, load newest first, search and delete")
    {
        let store = ConversationStore(folder: temporaryFolder("conversations"))
        var first = Conversation()
        first.title = "Planning a trip"
        first.updated = Date(timeIntervalSince1970: 1000)
        first.messages = [ChatMessage(role: .user, content: "Where is Bristol?")]
        var second = Conversation()
        second.title = "Swift help"
        second.updated = Date(timeIntervalSince1970: 2000)
        var reply = ChatMessage(role: .assistant, content: "Use a struct.")
        reply.reasoning = "thinking"
        reply.stats = MessageStats(tokensPerSecond: 51.2, timeToFirstTokenMS: 120, predictedTokens: 9, promptTokens: 20, stopReason: "Finished")
        reply.toolCalls = [ToolCall(id: "c1", name: "t", arguments: "{}")]
        second.messages = [reply]
        store.save(first)
        store.save(second)

        let loaded = store.loadAll()
        expectEqual(loaded.map { $0.title }, ["Swift help", "Planning a trip"])
        expectEqual(loaded[0].messages[0].stats?.tokensPerSecond, 51.2)
        expectEqual(loaded[0].messages[0].toolCalls?.first?.id, "c1")
        expectEqual(loaded.filter { $0.matches("bristol") }.map { $0.title }, ["Planning a trip"])
        expectEqual(loaded.filter { $0.matches("SWIFT") }.count, 1)
        expectEqual(loaded.filter { $0.matches("") }.count, 2)

        try Data("{ broken".utf8).write(to: store.folder.appendingPathComponent("junk.json"))
        store.delete(first.id)
        expectEqual(store.loadAll().map { $0.title }, ["Swift help"], "a damaged file is skipped")
    }

    test("Conversations: a new chat is named after its first line")
    {
        expectEqual(Conversation.title(from: "  Explain pointers\nplease"), "Explain pointers")
        expectEqual(Conversation.title(from: ""), "New chat")
        expect(Conversation.title(from: String(repeating: "x", count: 80)).count <= 51)
    }

    test("Settings: missing fields fall back to defaults and values survive a save")
    {
        let file = temporaryFolder("settings").appendingPathComponent("settings.json")
        try Data("{\"forceDark\":true,\"serverPort\":9000}".utf8).write(to: file)
        var settings = AppSettings.load(from: file)
        expectEqual(settings.forceDark, true)
        expectEqual(settings.serverPort, 9000)
        expectEqual(settings.preferredContext, 16384)
        expectEqual(settings.serverExposed, false)
        expectEqual(settings.serverOnNetwork, false, "this Mac only unless switched on")

        settings.perModel["a/b/c.gguf"] = ModelSettings(contextLength: 4096, gpuLayers: 20)
        settings.alwaysAllowedTools = ["stub:echo"]
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file), settings)
        expectEqual(AppSettings.load(from: file.deletingLastPathComponent().appendingPathComponent("none.json")), AppSettings())

        try Data("{\"preferredContext\":8192}".utf8).write(to: file)
        settings = AppSettings.load(from: file)
        expectEqual(settings.preferredContext, 16384, "the old default, never touched")
        settings.preferredContext = 8192
        settings.save(to: file)
        expectEqual(AppSettings.load(from: file).preferredContext, 8192, "chosen since then, so it stays")
        try Data("{\"preferredContext\":4096}".utf8).write(to: file)
        expectEqual(AppSettings.load(from: file).preferredContext, 4096, "a choice from before stays too")
    }

    test("Library: scan, import and delete GGUF files")
    {
        let library = ModelLibrary(folder: temporaryFolder("models"))
        var builder = GGUFBuilder()
        builder.string("general.architecture", "llama")
        builder.uint32("llama.block_count", 16)
        let outside = temporaryFolder("outside").appendingPathComponent("tiny-Q4_K_M.gguf")
        try builder.data(padding: 2048).write(to: outside)

        let target = library.destination(repo: "someone/Tiny-GGUF", fileName: "tiny-Q4_K_M.gguf")
        expect(target.path.hasSuffix("/someone/Tiny-GGUF/tiny-Q4_K_M.gguf"))
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: outside, to: target)
        try Data("partial".utf8).write(to: target.appendingPathExtension("part")) //A half download must not be listed

        let imported = try library.importFile(outside)
        expect(FileManager.default.fileExists(atPath: outside.path), "import copies, the original stays")
        expect(imported.path.contains("/imported/tiny-Q4_K_M/"))

        let models = library.scan()
        expectEqual(models.map { $0.id }, ["imported/tiny-Q4_K_M/tiny-Q4_K_M.gguf", "someone/Tiny-GGUF/tiny-Q4_K_M.gguf"])
        expectEqual(models[1].publisher, "someone")
        expectEqual(models[1].quantisation, "Q4_K_M")
        expectEqual(models[1].info?.blockCount, 16)

        try library.delete(models[0])
        expectEqual(library.scan().count, 1)
        expect(!FileManager.default.fileExists(atPath: library.folder.appendingPathComponent("imported").path), "the empty folder is tidied away")

        let fake = temporaryFolder("outside").appendingPathComponent("fake.gguf")
        try Data("nope".utf8).write(to: fake)
        do
        {
            try library.importFile(fake)
            expect(false, "a fake file should be refused")
        }
        catch
        {
        }
    }
}

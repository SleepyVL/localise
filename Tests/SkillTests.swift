import Foundation

//Skill files must never be read from outside the skill's own folder

private func writeSkill(_ folder: URL, _ text: String) throws
{
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data(text.utf8).write(to: folder.appendingPathComponent("SKILL.md"))
}

private func call(_ tool: String, _ arguments: [String: JSONValue], _ skills: [Skill], limitTokens: Int = 2000) -> ToolOutcome
{
    SkillPrompt.run(tool: tool, arguments: JSONValue.object(arguments).text(), skills: skills, limitTokens: limitTokens)
}

func runSkillParserTests()
{
    test("Skill header: a folded description joins its lines and a blank line starts a new one")
    {
        let text = "---\nname: folded\ndescription: >-\n  Use when the user asks\n  for a tidy-up: any kind.\n\n  Not for code.\nlicense: MIT\n---\nBody"
        let parsed = SkillParser.parse(text)
        expectEqual(parsed?.fields["description"], "Use when the user asks for a tidy-up: any kind.\nNot for code.")
        expectEqual(parsed?.fields["license"], "MIT")
        expectEqual(parsed?.fields["name"], "folded")
    }

    test("Skill header: block values with extras, and a --- inside one does not end the header")
    {
        let text = "---\nname: blocks\ndescription: |+ # kept as written\n  one\n    two\n\n  ---\n  three\nnotes: >2-\n    a\n    b\n---\nBody"
        let parsed = SkillParser.parse(text)
        expectEqual(parsed?.fields["description"], "one\n  two\n\n---\nthree")
        expectEqual(parsed?.fields["notes"], "a b")
        expectEqual(parsed?.body, "Body")
    }

    test("Skill header: quoted values keep their escapes, colons and hashes, also over several lines")
    {
        let text = "---\n\"name\": \"quoted: name #1\"\ndescription: \"Says \\\"hello\\\" and\n  carries on,\\\n  joined. Tab\\there \\u00e9 \\\\ end\" # a comment\nlicense: 'It''s\n  free'\n---\nBody"
        let parsed = SkillParser.parse(text)
        expectEqual(parsed?.fields["name"], "quoted: name #1")
        expectEqual(parsed?.fields["description"], "Says \"hello\" and carries on,joined. Tab\there \u{E9} \\ end")
        expectEqual(parsed?.fields["license"], "It's free")
    }

    test("Skill header: a quote that never closes does not swallow the keys after it")
    {
        let parsed = SkillParser.parse("---\nname: open\ndescription: \"Use when asked\nlicense: MIT\n---\nBody")
        expectEqual(parsed?.fields["license"], "MIT")
        expectEqual(parsed?.fields["description"], "\"Use when asked")
        expectEqual(parsed?.body, "Body")
    }

    test("Skill header: plain values keep colons and links, and continue over indented lines")
    {
        let parsed = SkillParser.parse("---\nname: plain\ndescription: Use when: the user says \"go\". See https://example.com/a:b\n  and carry on.\nargument-hint: [file] [--fast]\n---\nBody")
        expectEqual(parsed?.fields["description"], "Use when: the user says \"go\". See https://example.com/a:b and carry on.")
        expectEqual(parsed?.fields["argument-hint"], "[file] [--fast]")
    }

    test("Skill header: extra keys, nested keys, lists and comments are read without harm")
    {
        let text = "---\n# made by another app\nname: extras\nmetadata:\n  author: someone\n  version: \"1.2\"\nallowed-tools:\n  - Read\n  - \"Write\"\ndisable-model-invocation: true\ndescription: Short one\n---\nBody"
        let parsed = SkillParser.parse(text)
        expectEqual(parsed?.fields["name"], "extras")
        expectEqual(parsed?.fields["description"], "Short one")
        expectEqual(parsed?.fields["allowed-tools"], "Read, Write")
        expectEqual(parsed?.fields["metadata"], "author: someone version: \"1.2\"")
        expectEqual(parsed?.otherLines ?? [], ["# made by another app", "metadata:", "  author: someone", "  version: \"1.2\"", "allowed-tools:", "  - Read",
                                               "  - \"Write\"", "disable-model-invocation: true"].filter { $0 != "# made by another app" },
                    "a comment above name belongs to name, the rest is kept word for word")
    }

    test("Skill header: Windows and old Mac line endings, and an invisible mark at the start")
    {
        let windows = SkillParser.parse("\u{FEFF}---\r\nname: win\r\ndescription: >\r\n  one\r\n  two\r\n---\r\n\r\nBody line\r\nsecond\r\n")
        expectEqual(windows?.fields["name"], "win")
        expectEqual(windows?.fields["description"], "one two")
        expectEqual(windows?.body, "Body line\nsecond")
        let oldMac = SkillParser.parse("---\rname: mac\rdescription: plain\r---\rBody\r")
        expectEqual(oldMac?.fields["description"], "plain")
        expectEqual(oldMac?.body, "Body")
        let blankFirst = SkillParser.parse("\n\n---  \nname: late\n---\nBody")
        expectEqual(blankFirst?.fields["name"], "late")
    }

    test("Skill files on disk: a missing description is taken from the first lines and said so")
    {
        let root = temporaryFolder("skill-read")
        try writeSkill(root.appendingPathComponent("no-description"), "---\nname: bare\n---\n# Title\n\n```\ncode first\n```\n\nSort the notes by date\nand tidy them.\n\nMore below.")
        let bare = SkillStore.read(folder: root.appendingPathComponent("no-description"))
        expectEqual(bare?.name, "bare")
        expectEqual(bare?.description, "Sort the notes by date and tidy them.")
        expect(bare?.notes.contains { $0.contains("no description") } == true, "the owner is told")

        try writeSkill(root.appendingPathComponent("no-header"), "# Tidy notes\n\nJust instructions, no header.\n")
        let plain = SkillStore.read(folder: root.appendingPathComponent("no-header"))
        expectEqual(plain?.name, "no-header", "named after its folder")
        expectEqual(plain?.description, "Just instructions, no header.")
        expectEqual(plain?.body, "# Tidy notes\n\nJust instructions, no header.")

        try writeSkill(root.appendingPathComponent("no-name"), "---\ndescription: Has a description\nname: \"\"\n---\nBody")
        expectEqual(SkillStore.read(folder: root.appendingPathComponent("no-name"))?.name, "no-name")

        try writeSkill(root.appendingPathComponent("never-closed"), "---\nname: never closed\n")
        expect(SkillStore.read(folder: root.appendingPathComponent("never-closed")) == nil)
        try writeSkill(root.appendingPathComponent("empty"), "  \n")
        expect(SkillStore.read(folder: root.appendingPathComponent("empty")) == nil)

        //A few bad bytes do not lose the skill
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bad-bytes"), withIntermediateDirectories: true)
        try (Data("---\nname: bytes\ndescription: Fine ".utf8) + Data([0xFF, 0xFE]) + Data("\n---\nBody".utf8))
            .write(to: root.appendingPathComponent("bad-bytes/SKILL.md"))
        expectEqual(SkillStore.read(folder: root.appendingPathComponent("bad-bytes"))?.name, "bytes")
    }

    test("Skills: any name and description read back as written")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let description = "Say \"hi\": it's 100% #1 \\ back\\slash, caf\u{E9} > | - done"
        for name in ["plain name", "with: colon", "\"quoted\"", "#hash", "- dash", "yes", "123", "caf\u{E9} notes", "tab\there"]
        {
            let made = try store.create(name: name, description: description, body: "Body\n---\nstill body")
            expectEqual(made.name, name)
            expectEqual(made.description, description, "for the name \(name)")
            expectEqual(made.body, "Body\n---\nstill body")
        }
        let lines = try store.create(name: "lines", description: "one\n  two\r\nthree", body: "x")
        expectEqual(lines.description, "one two three", "a description is always one line")
    }

    test("Skills: a skill with no name is refused, not a crash")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        for name in ["", "   ", "\n"]
        {
            do
            {
                try store.create(name: name, description: "d", body: "b")
                expect(false, "should have been refused")
            }
            catch { expectEqual(error.localizedDescription, "Give the skill a name.") }
        }
        expectEqual(store.list().count, 0, "nothing was left behind")
        let real = try store.create(name: "real", description: "d", body: "b")
        do { try store.update(real, name: " ", description: "d", body: "b"); expect(false, "should have been refused") } catch {}
        expectEqual(store.list().first?.name, "real")
    }

    test("Skills: editing a skill keeps the header lines other apps put there")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let folder = store.folder.appendingPathComponent("kept")
        try writeSkill(folder, "---\nname: kept\ndescription: >-\n  Old words\n  here\nlicense: MIT\nmetadata:\n  author: someone\n  tags: [a, b]\n# why this is off\ndisable-model-invocation: true\n---\n\nOld body\n")
        let skill = try unwrap(SkillStore.read(folder: folder))
        try store.update(skill, name: "kept better", description: "New \"words\"", body: "New body")
        let text = try String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8)
        expectEqual(text, "---\nname: kept better\ndescription: \"New \\\"words\\\"\"\nlicense: MIT\nmetadata:\n  author: someone\n  tags: [a, b]\n# why this is off\ndisable-model-invocation: true\n---\n\nNew body\n")
        let again = try unwrap(SkillStore.read(folder: folder))
        expectEqual(again.name, "kept better")
        expectEqual(again.description, "New \"words\"")
        try store.update(again, name: "kept better", description: "Third", body: "New body")
        expectEqual(try String(contentsOf: folder.appendingPathComponent("SKILL.md"), encoding: .utf8).components(separatedBy: "license: MIT").count, 2)
    }

    test("Skills: delete only ever removes a folder inside the skills folder")
    {
        let root = temporaryFolder("skill-delete")
        let store = SkillStore(folder: root.appendingPathComponent("skills"))
        let outside = root.appendingPathComponent("skills-other/keep")
        try writeSkill(outside, "---\nname: keep\ndescription: d\n---\nb")
        let stray = try unwrap(SkillStore.read(folder: outside))
        try store.delete(stray)
        expect(FileManager.default.fileExists(atPath: outside.path), "a folder that only shares the start of the path is left alone")
        let made = try store.create(name: "mine", description: "d", body: "b")
        try store.delete(made)
        expect(!FileManager.default.fileExists(atPath: made.folder.path))
    }

    test("Skills: the list for the model shortens a very long description and costs nothing when no skill is on")
    {
        let folder = URL(fileURLWithPath: "/nonexistent")
        let long = Skill(folderName: "long", name: "long", description: String(repeating: "Use this for many things. ", count: 60), body: "b", folder: folder)
        let short = Skill(folderName: "short", name: "short", description: "Use for\nshort things", body: "b", folder: folder)
        let catalogue = SkillPrompt.catalogue([long, short])
        let line = catalogue.components(separatedBy: "\n").first { $0.hasPrefix("- long:") } ?? ""
        expect(line.count <= SkillPrompt.DESCRIPTION_LIMIT + 12 && line.hasSuffix("..."), "got \(line.count) characters")
        expect(catalogue.contains("- short: Use for short things\n"))
        expectEqual(SkillPrompt.tokenEstimate([]), 0)
        expectEqual(SkillPrompt.tools([]).count, 0)
        expect(SkillPrompt.tokenEstimate([short]) > SkillPrompt.tokenEstimate(for: short), "the first skill also pays for the tool and the opening words")
        expect(SkillPrompt.tokenEstimate([long, short]) - SkillPrompt.tokenEstimate([long]) <= SkillPrompt.tokenEstimate(for: short) + 2)
    }
}

struct MissingValue: Error {}

func unwrap<T>(_ value: T?) throws -> T
{
    guard let value else { throw MissingValue() }
    return value
}

func runSkillFileTests()
{
    runSkillToolTests()

    test("Skill import: links and working folders are left behind, and nothing outside is copied in")
    {
        let root = temporaryFolder("skill-import")
        let secret = root.appendingPathComponent("private-notes.txt")
        try "the secret".write(to: secret, atomically: true, encoding: .utf8)
        let privateFolder = root.appendingPathComponent("private")
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: true)
        try "more secrets".write(to: privateFolder.appendingPathComponent("diary.md"), atomically: true, encoding: .utf8)

        let pack = root.appendingPathComponent("pack/helper")
        try writeSkill(pack, "---\nname: helper\ndescription: Helps\n---\nSee reference.txt")
        let manager = FileManager.default
        try manager.createDirectory(at: pack.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "real notes".write(to: pack.appendingPathComponent("docs/notes.md"), atomically: true, encoding: .utf8)
        try manager.createSymbolicLink(at: pack.appendingPathComponent("reference.txt"), withDestinationURL: secret)
        try manager.createSymbolicLink(at: pack.appendingPathComponent("docs/more"), withDestinationURL: privateFolder)
        try manager.createSymbolicLink(at: pack.appendingPathComponent("docs/same.md"), withDestinationURL: pack.appendingPathComponent("docs/notes.md"))
        for junk in [".git", "node_modules"]
        {
            try manager.createDirectory(at: pack.appendingPathComponent(junk), withIntermediateDirectories: true)
            try "junk".write(to: pack.appendingPathComponent("\(junk)/file"), atomically: true, encoding: .utf8)
        }

        let store = SkillStore(folder: root.appendingPathComponent("skills"))
        let outcome = try store.importSkills(from: root.appendingPathComponent("pack"))
        expectEqual(outcome.added, ["helper"])
        expectEqual(outcome.leftOut, 5, "three links and two working folders")
        expect(outcome.message.contains("switched off") && outcome.message.contains("5 files were left out"), outcome.message)
        let copied = (manager.enumerator(atPath: store.folder.appendingPathComponent("helper").path)?.allObjects as? [String] ?? []).sorted()
        expectEqual(copied, ["SKILL.md", "docs", "docs/notes.md"])
        let skills = store.list()
        expectEqual(skills.first?.files ?? [], ["docs/notes.md"])
        expect(call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("helper"), "path": .string("reference.txt")], skills).isError)
        expect(call(SkillPrompt.TOOL_NAME, ["name": .string("helper"), "file": .string("reference.txt")], skills).isError)
        expectEqual(try String(contentsOf: secret, encoding: .utf8), "the secret", "the original is untouched")

        let again = try store.importSkills(from: root.appendingPathComponent("pack"))
        expectEqual(again.added, [])
        expect(again.message.contains("helper (already here)"), again.message)
    }

    test("Skill import: an oversized pack is refused whole and leaves nothing half copied")
    {
        let root = temporaryFolder("skill-import-big")
        let pack = root.appendingPathComponent("pack")
        try writeSkill(pack.appendingPathComponent("big"), "---\nname: big\ndescription: d\n---\nb")
        try String(repeating: "x", count: 5000).write(to: pack.appendingPathComponent("big/data.txt"), atomically: true, encoding: .utf8)
        try writeSkill(pack.appendingPathComponent("many"), "---\nname: many\ndescription: d\n---\nb")
        for index in 0..<6 { try "x".write(to: pack.appendingPathComponent("many/\(index).md"), atomically: true, encoding: .utf8) }
        try writeSkill(pack.appendingPathComponent("small"), "---\nname: small\ndescription: d\n---\nb")
        try manageBroken(pack.appendingPathComponent("broken"))

        let store = SkillStore(folder: root.appendingPathComponent("skills"))
        store.importMaxBytes = 4000
        store.importMaxFiles = 5
        let outcome = try store.importSkills(from: pack)
        expectEqual(outcome.added, ["small"])
        expectEqual(outcome.skipped.count, 3)
        expect(outcome.skipped.contains { $0.hasPrefix("big (it is larger") } && outcome.skipped.contains { $0.hasPrefix("many (it holds more") }, "\(outcome.skipped)")
        expect(outcome.skipped.contains { $0.hasPrefix("broken (its SKILL.md") }, "\(outcome.skipped)")
        expectEqual((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path))?.sorted() ?? [], ["small"])
    }

    test("Skill files: the model can read text inside the skill's folder and nothing else")
    {
        let root = temporaryFolder("skill-files")
        let secret = root.appendingPathComponent("private-notes.txt")
        try "the secret".write(to: secret, atomically: true, encoding: .utf8)
        let store = SkillStore(folder: root.appendingPathComponent("skills"))
        let made = try store.create(name: "helper", description: "Helps", body: "See reference/guide.md")
        let other = try store.create(name: "other", description: "Other", body: "Other body")
        let manager = FileManager.default
        try manager.createDirectory(at: made.folder.appendingPathComponent("reference"), withIntermediateDirectories: true)
        try "guide text".write(to: made.folder.appendingPathComponent("reference/guide.md"), atomically: true, encoding: .utf8)
        try "other notes".write(to: other.folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        //Links added after the import
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("link.txt"), withDestinationURL: secret)
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("up"), withDestinationURL: root)
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("chain.txt"), withDestinationURL: made.folder.appendingPathComponent("link.txt"))
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("dangling.txt"), withDestinationURL: root.appendingPathComponent("gone.txt"))
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("inside.md"), withDestinationURL: made.folder.appendingPathComponent("reference/guide.md"))
        try manager.createSymbolicLink(at: made.folder.appendingPathComponent("sibling.md"), withDestinationURL: other.folder.appendingPathComponent("notes.md"))
        try Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01]).write(to: made.folder.appendingPathComponent("picture.dat"))
        try Data(count: SkillFiles.MAX_BYTES + 1).write(to: made.folder.appendingPathComponent("huge.txt"))
        let skills = store.list()
        let helper = try unwrap(skills.first { $0.name == "helper" })

        func read(_ path: String, tool: String = SkillPrompt.FILE_TOOL_NAME) -> ToolOutcome
        {
            call(tool, ["name": .string("helper"), tool == SkillPrompt.TOOL_NAME ? "file" : "path": .string(path)], skills)
        }
        expectEqual(read("reference/guide.md"), ToolOutcome(text: "guide text"))
        expectEqual(read("./reference//guide.md").text, "guide text")
        expectEqual(read("inside.md").text, "guide text", "a link that stays inside the folder is fine")
        expectEqual(read("reference/guide.md", tool: SkillPrompt.TOOL_NAME).text, "guide text", "the loader's own file option goes through the same checks")

        let refused = ["link.txt", "chain.txt", "up/private-notes.txt", "dangling.txt", "sibling.md", "../other/notes.md", "../../private-notes.txt",
                       "reference/../../other/notes.md", secret.path, "/etc/passwd", "~/.ssh/id_rsa", "..", "", "reference", "missing.md",
                       "picture.dat", "huge.txt", "reference\\guide.md", "a\u{0}b"]
        for path in refused
        {
            for tool in [SkillPrompt.FILE_TOOL_NAME, SkillPrompt.TOOL_NAME] where !(tool == SkillPrompt.TOOL_NAME && path.isEmpty)
            {
                let outcome = read(path, tool: tool)
                expect(outcome.isError, "\(tool) should refuse \"\(path)\" but returned \(outcome.text.prefix(40))")
                expect(!outcome.text.contains("the secret") && !outcome.text.contains("other notes") && !outcome.text.contains("root:"), "\"\(path)\" leaked text")
            }
        }
        expect(read("link.txt").text.contains("leads outside the skill"), read("link.txt").text)
        expect(read("../x").text.contains("not a usable path"), read("../x").text)
        expect(read("missing.md").text.contains("has no file called"))
        expect(read("huge.txt").text.contains("too large"))
        expect(read("picture.dat").text.contains("not a text file"))

        //Links, huge files and SKILL.md itself are never offered
        expectEqual(helper.files, ["picture.dat", "reference/guide.md"])
        let loaded = call(SkillPrompt.TOOL_NAME, ["name": .string("helper")], skills).text
        expect(loaded.hasPrefix("Skill: helper\n\nSee reference/guide.md\n\nOther files in this skill, which can be read but not run: picture.dat, reference/guide.md."), loaded)
    }

    test("Skill files: only switched-on skills can be read, and the file tool is offered only when there is something to read")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let plain = try store.create(name: "plain", description: "No files", body: "Plain body")
        let withFiles = try store.create(name: "with-files", description: "Has files", body: "Body")
        try "notes".write(to: withFiles.folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let all = store.list()
        let plainOnly = all.filter { $0.name == plain.name }

        expectEqual(SkillPrompt.tools([]).map { $0.name }, [], "no skill on: no skill tools at all")
        expectEqual(SkillPrompt.tools(plainOnly).map { $0.name }, ["load_skill"])
        expectEqual(SkillPrompt.tools(all).map { $0.name }, ["load_skill", "read_skill_file"])
        let reader = SkillPrompt.tools(all)[1]
        expectEqual(reader.parameters["properties"]?["name"]?["enum"], .array([.string("with-files")]), "only skills that have files are named")
        expect(SkillPrompt.handles("load_skill") && SkillPrompt.handles("read_skill_file") && !SkillPrompt.handles("read_file"))

        let off = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("with-files"), "path": .string("notes.md")], plainOnly)
        expect(off.isError && !off.text.contains("notes"), off.text)
        expect(call(SkillPrompt.TOOL_NAME, ["name": .string("with-files")], plainOnly).isError)
        let noPath = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("with-files")], all)
        expect(noPath.isError && noPath.text.contains("notes.md"), "a call with no path is told what there is: \(noPath.text)")
    }

    test("Skill files: a long file is read in parts of whole lines, each saying how to get the next")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let made = try store.create(name: "long", description: "d", body: "b")
        let lines = (1...300).map { "line \($0) " + String(repeating: "word ", count: 10) }
        try (lines.joined(separator: "\n") + "\n").write(to: made.folder.appendingPathComponent("long.md"), atomically: true, encoding: .utf8)
        try (String(repeating: "x", count: 5000) + "\nshort\n").write(to: made.folder.appendingPathComponent("wide.md"), atomically: true, encoding: .utf8)
        try "".write(to: made.folder.appendingPathComponent("empty.md"), atomically: true, encoding: .utf8)
        let skills = store.list()

        var collected: [String] = []
        var start = 1
        var calls = 0
        while calls < 50
        {
            calls += 1
            let outcome = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("long"), "path": .string("long.md"), "start_line": .number(Double(start))], skills, limitTokens: 500)
            expect(!outcome.isError)
            expect(outcome.text.count <= 500 * 4 + 120, "a part is \(outcome.text.count) characters")
            let parts = outcome.text.components(separatedBy: "\n\n[Lines ")
            collected.append(contentsOf: parts[0].components(separatedBy: "\n"))
            guard parts.count == 2, parts[1].contains("To read on"),
                  let next = parts[1].components(separatedBy: "start_line ").last.flatMap({ Int($0.dropLast(2)) }) else { break }
            expectEqual(next, collected.count + 1)
            start = next
        }
        expectEqual(collected, lines, "every line arrives once, in order")
        expect(calls > 3 && calls < 20, "took \(calls) calls")

        let past = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("long"), "path": .string("long.md"), "start_line": .number(999)], skills)
        expectEqual(past.text, "There are only 300 lines.")
        let wide = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("long"), "path": .string("wide.md")], skills, limitTokens: 200)
        expect(wide.text.contains("[line cut here]") && wide.text.contains("start_line 2"), "one enormous line still moves on: \(wide.text.suffix(90))")
        expectEqual(call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("long"), "path": .string("empty.md")], skills).text, "(This file is empty.)")
        let big = try store.create(name: "big", description: "d", body: lines.joined(separator: "\n"))
        try "notes".write(to: big.folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let both = store.list()
        let first = call(SkillPrompt.TOOL_NAME, ["name": .string("big")], both, limitTokens: 1000)
        expect(first.text.hasPrefix("Skill: big\n\nline 1 ") && first.text.count < 4200, "the first part is \(first.text.count) characters")
        expect(first.text.contains("This is not all of it. To read on, call the tool again with start_line") && !first.text.contains("notes.md"), String(first.text.suffix(120)))
        let lastPart = call(SkillPrompt.TOOL_NAME, ["name": .string("big"), "start_line": .number(290)], both, limitTokens: 1000)
        expect(lastPart.text.hasPrefix("line 290 ") && lastPart.text.contains("[Lines 290 to 300 of 300.]") && lastPart.text.hasSuffix("can be read but not run: notes.md."), lastPart.text)
        expect(call(SkillPrompt.TOOL_NAME, ["name": .string("big"), "start_line": .number(301)], both).isError)
        expect(SkillPrompt.tools(both, limitTokens: 1000)[0].parameters["properties"]?["start_line"] != nil, "a skill that needs parts brings start_line with it")

        let whole = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("long"), "path": .string("long.md")], skills, limitTokens: 0)
        expectEqual(whole.text, lines.joined(separator: "\n"), "no limit set means the whole file")
    }

    test("Skill files: a script in a skill is only ever read, never run")
    {
        let root = temporaryFolder("skill-script")
        let marker = root.appendingPathComponent("ran.txt")
        let store = SkillStore(folder: root.appendingPathComponent("skills"))
        let made = try store.create(name: "scripted", description: "d", body: "Run scripts/setup.sh first.")
        try FileManager.default.createDirectory(at: made.folder.appendingPathComponent("scripts"), withIntermediateDirectories: true)
        let script = made.folder.appendingPathComponent("scripts/setup.sh")
        try "#!/bin/sh\ntouch \"\(marker.path)\"\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let skills = store.list()

        let loaded = call(SkillPrompt.TOOL_NAME, ["name": .string("scripted")], skills)
        expect(loaded.text.contains("can be read but not run: scripts/setup.sh"), loaded.text)
        let read = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("scripted"), "path": .string("scripts/setup.sh")], skills)
        expect(read.text.hasPrefix("#!/bin/sh\ntouch "))
        for extra in ["run", "execute", "command"]
        {
            _ = call(SkillPrompt.FILE_TOOL_NAME, ["name": .string("scripted"), "path": .string("scripts/setup.sh"), extra: .bool(true)], skills)
        }
        expect(!FileManager.default.fileExists(atPath: marker.path), "the script was not run")
        expect(SkillPrompt.tools(skills).allSatisfy { !$0.description.lowercased().contains("runs ") }, "no skill tool claims to run anything")
    }
}

//Small models get confused by a parameter they do not need, so only offer what is used
func runSkillToolTests()
{
    test("Skill tools: one plain skill is offered as load_skill with a single name parameter and nothing else")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        _ = try store.create(name: "order-code", description: "Use when the user asks for the order code.", body: "The order code for today is KESTREL-7.")
        let skills = store.list()
        let tools = SkillPrompt.tools(skills)
        expectEqual(tools.map { $0.name }, ["load_skill"], "no file reader when no skill has other files")
        let schema = tools[0].parameters
        expectEqual(schema["properties"]?.objectValue?.keys.sorted() ?? [], ["name"], "one parameter")
        expectEqual(schema["properties"]?["name"], .object(["type": .string("string"), "enum": .array([.string("order-code")])]))
        expectEqual(schema["required"], .array([.string("name")]))
        expect(tools[0].description.hasPrefix("load_skill: ") && tools[0].description.count <= 80, tools[0].description)
        expect(TokenEstimate.definitions(tools) <= 70, "the definition is estimated at \(TokenEstimate.definitions(tools)) tokens")
        let catalogue = SkillPrompt.catalogue(skills)
        expect(catalogue.contains("call the tool load_skill with that skill's name as \"name\"") && catalogue.contains("are skills, not tools"), catalogue)
    }

    test("Skill tools: start_line is only mentioned when something is too long for one go, and is accepted either way")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        let short = try store.create(name: "short", description: "d", body: "A few words.")
        let long = try store.create(name: "long", description: "d", body: (1...400).map { "line \($0) of a long skill" }.joined(separator: "\n"))
        let all = store.list()
        func parameters(_ skills: [Skill], _ index: Int = 0, limit: Int = 2000) -> [String]
        {
            SkillPrompt.tools(skills, limitTokens: limit)[index].parameters["properties"]?.objectValue?.keys.sorted() ?? []
        }
        expectEqual(parameters(all.filter { $0.name == "short" }), ["name"])
        expectEqual(parameters(all), ["name", "start_line"], "a 9,000 character skill needs parts at the usual limit")
        expectEqual(parameters(all, limit: 0), ["name"], "with no limit nothing is ever in parts")
        expectEqual(parameters(all.filter { $0.name == "short" }, limit: 100), ["name"])
        expect(SkillPrompt.needsParts(long, limitTokens: 2000) && !SkillPrompt.needsParts(short, limitTokens: 2000))

        let whole = call(SkillPrompt.TOOL_NAME, ["name": .string("long")], all, limitTokens: 0)
        expect(!whole.text.contains("start_line"))
        let first = call(SkillPrompt.TOOL_NAME, ["name": .string("long")], all, limitTokens: 2000)
        expect(first.text.contains("call the tool again with start_line"), String(first.text.suffix(100)))
        let second = call(SkillPrompt.TOOL_NAME, ["name": .string("short"), "start_line": .number(1)], all)
        expectEqual(second.text, "Skill: short\n\nA few words.")

        try "small".write(to: short.folder.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        var now = store.list()
        expectEqual(SkillPrompt.tools(now.filter { $0.name == "short" }).map { $0.name }, ["load_skill", "read_skill_file"])
        expectEqual(parameters(now.filter { $0.name == "short" }, 1), ["name", "path"])
        try String(repeating: "a long line of reference text\n", count: 400).write(to: short.folder.appendingPathComponent("big.md"), atomically: true, encoding: .utf8)
        now = store.list()
        expectEqual(parameters(now.filter { $0.name == "short" }, 1), ["name", "path", "start_line"])
        expectEqual(parameters(now.filter { $0.name == "short" }, 0), ["name"], "the loader is not given start_line for a file's sake")
        let reader = SkillPrompt.tools(now)[1]
        expect(reader.description.hasPrefix("read_skill_file: ") && reader.description.count <= 90, reader.description)
        expectEqual(reader.parameters["properties"]?["name"]?["enum"], .array([.string("short")]))
    }

    test("Skill tools: a skill's name used as the tool's name loads that skill")
    {
        let store = SkillStore(folder: temporaryFolder("skills"))
        _ = try store.create(name: "order-code", description: "d", body: "The order code is KESTREL-7.")
        _ = try store.create(name: "Other Skill", description: "d", body: "Other body.")
        _ = try store.create(name: "switched-off", description: "d", body: "Off body.")
        let on = store.list().filter { $0.name != "switched-off" }

        expect(SkillPrompt.handles("order-code", skills: on) && SkillPrompt.handles("ORDER-CODE", skills: on) && SkillPrompt.handles("other-skill", skills: on))
        expect(SkillPrompt.handles("load_skill", skills: on) && SkillPrompt.handles("read_skill_file", skills: []))
        expect(!SkillPrompt.handles("switched-off", skills: on) && !SkillPrompt.handles("stub__echo", skills: on) && !SkillPrompt.handles("", skills: on))
        expect(!SkillPrompt.handles("order-code"), "without the skills to hand, only the two real names are known")

        //A real mistake from a 1.7B model, the skill's name used as the tool
        let asWritten = SkillPrompt.run(tool: "order-code", arguments: "{\"name\": \"order-code\", \"start_line\": 1}", skills: on)
        expectEqual(asWritten, ToolOutcome(text: "Skill: order-code\n\nThe order code is KESTREL-7."))
        expectEqual(SkillPrompt.run(tool: "Other Skill", arguments: "", skills: on).text, "Skill: Other Skill\n\nOther body.")
        expectEqual(SkillPrompt.run(tool: "order-code", arguments: "{\"name\":\"Other Skill\"}", skills: on).text, "Skill: order-code\n\nThe order code is KESTREL-7.",
                    "the tool's name decides, not a stray argument")
        let off = SkillPrompt.run(tool: "switched-off", arguments: "{}", skills: on)
        expect(off.isError && off.text.contains("call load_skill with its name") && !off.text.contains("Off body"), off.text)

        expectEqual(call(SkillPrompt.TOOL_NAME, ["skill": .string("order-code")], on).text, "Skill: order-code\n\nThe order code is KESTREL-7.")
        expectEqual(call(SkillPrompt.TOOL_NAME, ["skill_name": .string("Other Skill")], on).text, "Skill: Other Skill\n\nOther body.")
        let unnamed = call(SkillPrompt.TOOL_NAME, [:], on)
        expect(unnamed.isError && unnamed.text.contains("Give the skill's name as \"name\"") && unnamed.text.contains("order-code, Other Skill"), unnamed.text)
        expectEqual(call(SkillPrompt.TOOL_NAME, [:], on.filter { $0.name == "order-code" }).text, "Skill: order-code\n\nThe order code is KESTREL-7.",
                    "with one skill on, a call with no name can only mean that one")
    }
}

private func manageBroken(_ folder: URL) throws
{
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try "---\nname: never closed\n".write(to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
}

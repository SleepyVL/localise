import Foundation

//Most of these try to get out of the chosen folder

func runFileToolTests()
{
    let manager = FileManager.default
    let made = manager.temporaryDirectory.appendingPathComponent("localise-files-" + UUID().uuidString)
    defer { try? manager.removeItem(at: made) }
    for name in ["home/Desktop/Games", "home/Library/LaunchAgents", "home/Desktop/.hidden", "home/Desktopper", "home/Data/chats", "Trash", "home/Backup/Users/me/Library"]
    {
        try? manager.createDirectory(at: made.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    guard let root = FilePlace.real(made.path) else { expect(false, "no folder to test in"); return }
    let home = root + "/home"
    let desktop = home + "/Desktop"
    let own = [home + "/Data"]
    func put(_ text: String, _ path: String) { try? Data(text.utf8).write(to: URL(fileURLWithPath: path)) }
    func text(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }
    put("secret", home + "/secret.txt")
    put("one\ntwo\nthree\n", desktop + "/list.txt")
    put("key", desktop + "/.hidden/key")
    put("near", home + "/Desktopper/near.txt")
    put("{}", home + "/Data/mcp.json")
    try? manager.createSymbolicLink(atPath: desktop + "/way out", withDestinationPath: home)
    try? manager.createSymbolicLink(atPath: desktop + "/secret link", withDestinationPath: home + "/secret.txt")
    try? manager.createSymbolicLink(atPath: desktop + "/broken", withDestinationPath: home + "/not there yet.txt")
    try? manager.createSymbolicLink(atPath: desktop + "/inside link", withDestinationPath: desktop + "/list.txt")

    let settings = FileSettings(on: true, folders: [desktop])
    func plan(_ tool: String, _ arguments: [String: JSONValue], _ settings: FileSettings) -> (plan: FilePlan?, problem: String?)
    {
        do { return (try FileTools.plan(tool, arguments: .object(arguments), settings: settings, home: home, forbidden: own), nil) }
        catch { return (nil, (error as? FileProblem)?.text ?? "other") }
    }
    func plan(_ tool: String, _ path: String, _ more: [String: JSONValue] = [:]) -> (plan: FilePlan?, problem: String?)
    {
        plan(tool, more.merging(["path": .string(path)]) { own, _ in own }, settings)
    }
    //Its own Trash, so nothing is left in the real one
    func bin(_ path: String) throws -> String?
    {
        let place = root + "/Trash/" + UUID().uuidString
        try manager.moveItem(atPath: path, toPath: place)
        return place
    }
    func run(_ plan: FilePlan, _ settings: FileSettings) -> ToolOutcome { FileTools.run(plan, settings: settings, limitTokens: 2000, home: home, forbidden: own, trash: bin) }
    func inBin(_ wanted: String) -> Bool { ((try? manager.contentsOfDirectory(atPath: root + "/Trash")) ?? []).contains { text(root + "/Trash/" + $0) == wanted } }

    test("File tool: nothing is offered or run while it is off or has no folder")
    {
        expect(FileTools.specs(FileSettings()).isEmpty)
        expect(FileTools.specs(FileSettings(on: true)).isEmpty)
        expect(FileTools.specs(FileSettings(on: false, folders: [desktop])).isEmpty)
        expectEqual(FileTools.specs(settings).map(\.name), FileTools.NAMES)
        expect(plan("read_file", ["path": .string(desktop + "/list.txt")], FileSettings(on: false, folders: [desktop])).plan == nil)
        expectEqual(ToolSettings().files, FileSettings())
        expect(FileTools.tokenEstimate(settings) < 700, "costs \(FileTools.tokenEstimate(settings)) tokens")
    }

    test("File tool: every way of writing a path inside the folder leads to the same file")
    {
        for path in [desktop + "/list.txt", "~/Desktop/list.txt", "Desktop/list.txt", "list.txt", "./list.txt", desktop + "//./list.txt", " " + desktop + "/list.txt\n",
                     desktop + "/inside link", desktop.uppercased() + "/LIST.TXT"]
        {
            expectEqual(plan("read_file", path).plan?.place.path, desktop + "/list.txt", path)
        }
        expectEqual(plan("write_file", "~/Desktop/Pacman/deep/index.html", ["content": .string("x")]).plan?.place.path, desktop + "/Pacman/deep/index.html")
    }

    test("File tool: no path leads out of the folder")
    {
        let out = [home + "/secret.txt", "~/secret.txt", desktop + "/../secret.txt", "../secret.txt", "Games/../../secret.txt", desktop + "/way out/secret.txt",
                   desktop + "/way out/new.txt", desktop + "/secret link", desktop + "/broken", desktop + "/broken/new.txt", home + "/Desktopper/near.txt", home, "/", "/etc/hosts",
                   "~root/x", "file://" + home + "/secret.txt", desktop + "/a\u{0}/b", desktop + "/a\u{202E}txt.b", "", "   "]
        for path in out
        {
            for tool in FileTools.NAMES
            {
                let tried = plan(tool, path, ["content": .string("x"), "old_text": .string("secret"), "new_text": .string("x")]).plan
                expect(tried == nil || FilePlace.isInside(tried!.place.path, desktop), "\(tool) \(path) reached \(tried?.place.path ?? "")")
                if ["", "   ", "/", home].contains(path) { expect(tried == nil, "\(tool) \(path)") }
            }
        }
        expectEqual(text(home + "/secret.txt"), "secret")
    }

    test("File tool: Localise's own folder stays shut even when the folder around it is chosen")
    {
        let wide = FileSettings(on: true, folders: [home], saveWithoutAsking: true)
        for path in ["~/Data/mcp.json", "~/Data", "~/Data/chats/new.json", "~/DATA/tools.json"]
        {
            for tool in FileTools.NAMES
            {
                expect(plan(tool, ["path": .string(path), "content": .string("x"), "old_text": .string("{}"), "new_text": .string("x")], wide).plan == nil, "\(tool) \(path)")
            }
        }
    }

    test("File tool: the disk's other doors do not lead past the checks")
    {
        let all = FileSettings(on: true, folders: ["/"], saveWithoutAsking: true)
        guard let state = FileState.of(home + "/Data") else { expect(false); return }
        var info = stat()
        stat(home + "/Data", &info)
        for path in ["/.nofollow" + home + "/Data/mcp.json", "/.resolve/1" + home + "/Data/mcp.json", "/.vol/\(info.st_dev)/\(state.inode)/mcp.json", "/.VOL/\(info.st_dev)/\(state.inode)/new.json",
                     "/System/Volumes/Data" + home + "/Data/mcp.json"]
        {
            expect(plan("read_file", ["path": .string(path)], all).plan == nil, path)
            expect(plan("write_file", ["path": .string(path), "content": .string("x")], all).plan == nil, path)
        }
        expect(FilePlace.leads(home + "/Data/a/b/c", into: home + "/Data"))
        expect(!FilePlace.leads(home + "/Desktop/a", into: home + "/Data"))
    }

    test("File tool: saving is asked about, looking is not, and hidden or Library places always are")
    {
        let easy = FileSettings(on: true, folders: [desktop], saveWithoutAsking: true)
        let wide = FileSettings(on: true, folders: [home], saveWithoutAsking: true)
        expectEqual(plan("read_file", "list.txt").plan?.mustAsk(settings), false)
        expectEqual(plan("list_folder", desktop).plan?.mustAsk(settings), false)
        expectEqual(plan("write_file", "new.txt", ["content": .string("x")]).plan?.mustAsk(settings), true)
        expectEqual(plan("make_folder", "New").plan?.mustAsk(settings), true)
        expectEqual(plan("write_file", "new.txt", ["content": .string("x")]).plan?.mustAsk(easy), false)
        expectEqual(plan("read_file", ".hidden/key").plan?.mustAsk(easy), true)
        expectEqual(plan("write_file", ".zshrc", ["content": .string("x")]).plan?.mustAsk(easy), true)
        expectEqual(plan("write_file", ["path": .string("~/library/LaunchAgents/x.plist"), "content": .string("x")], wide).plan?.mustAsk(wide), true)
        let review = plan("write_file", ".zshrc", ["content": .string("x")]).plan.map(FileReview.init)
        expectEqual(review?.canAlways, false)
        expectEqual(review?.warnings.count, 1)
    }

    test("File tool: a file is saved with its folders, whole, and can be read and listed")
    {
        let page = "<html>\n<b>1 &lt; 2</b> \u{1F47B}\n</html>\n"
        guard let made = plan("write_file", "Pacman/index.html", ["content": .string(page)]).plan else { expect(false); return }
        expect(!manager.fileExists(atPath: desktop + "/Pacman"), "planning changed something")
        let outcome = run(made, settings)
        expect(!outcome.isError && outcome.text.contains("3 lines"), outcome.text)
        expectEqual(text(desktop + "/Pacman/index.html"), page)
        expectEqual(try? manager.contentsOfDirectory(atPath: desktop + "/Pacman"), ["index.html"], "something was left behind")
        let read = plan("read_file", "Pacman/index.html").plan.map { run($0, settings) }
        expect(read?.text.contains("1 &lt; 2") == true)
        let listed = plan("list_folder", "Desktop").plan.map { run($0, settings).text } ?? ""
        expect(listed.contains("Pacman/") && listed.contains("list.txt (14 bytes)") && listed.contains("(1 hidden)") && !listed.contains(".hidden"), listed)
        expect(run(made, settings).isError, "the same plan ran twice")
    }

    test("File tool: a long file is read in parts")
    {
        put((1...3000).map { "line \($0)" }.joined(separator: "\n"), desktop + "/long.txt")
        let first = plan("read_file", "long.txt").plan.map { run($0, settings).text } ?? ""
        guard let mark = first.range(of: "start_line "), let next = Int(first[mark.upperBound...].prefix { $0.isNumber }) else { expect(false, String(first.suffix(200))); return }
        let second = plan("read_file", "long.txt", ["start_line": .number(Double(next))]).plan.map { run($0, settings).text } ?? ""
        expect(second.hasPrefix("line \(next)\n"))
    }

    test("File tool: only the exact text that was asked about is changed")
    {
        expect(plan("edit_file", "list.txt", ["old_text": .string("four"), "new_text": .string("x")]).problem?.contains("not in the file") == true)
        expect(plan("edit_file", "list.txt", ["old_text": .string("t"), "new_text": .string("x")]).problem?.contains("more than once") == true)
        expect(plan("edit_file", "list.txt", ["old_text": .string(""), "new_text": .string("x")]).plan == nil)
        chmod(desktop + "/list.txt", 0o600)
        guard let change = plan("edit_file", "list.txt", ["old_text": .string("two"), "new_text": .string("2")]).plan else { expect(false); return }
        expect(!run(change, settings).isError)
        expectEqual(text(desktop + "/list.txt"), "one\n2\nthree\n")
        expectEqual(FileState.of(desktop + "/list.txt")?.permissions, 0o600)
    }

    test("File tool: what changed after the question is not touched")
    {
        put("first", desktop + "/race.txt")
        let replace = plan("write_file", "race.txt", ["content": .string("mine")]).plan
        let edit = plan("edit_file", "race.txt", ["old_text": .string("first"), "new_text": .string("mine")]).plan
        put("someone else's work", desktop + "/race.txt")
        for tried in [replace, edit].compactMap({ $0 }) { expect(run(tried, settings).isError) }
        expectEqual(text(desktop + "/race.txt"), "someone else's work")
        //The folder can change between asking and writing, so each case must be refused
        let new = plan("write_file", "taken.txt", ["content": .string("mine")]).plan
        put("theirs", desktop + "/taken.txt")
        expect(new.map { run($0, settings).isError } == true)
        expectEqual(text(desktop + "/taken.txt"), "theirs")
        let deep = plan("write_file", "Games/score.txt", ["content": .string("mine")]).plan
        try? manager.removeItem(atPath: desktop + "/Games")
        try? manager.createSymbolicLink(atPath: desktop + "/Games", withDestinationPath: home)
        expect(deep.map { run($0, settings).isError } == true)
        expect(!manager.fileExists(atPath: home + "/score.txt"))
        let later = plan("write_file", "later.txt", ["content": .string("mine")]).plan
        expect(later.map { run($0, FileSettings(on: true, folders: [home + "/Desktopper"])).isError } == true)
        expect(later.map { run($0, FileSettings(on: false, folders: [desktop])).isError } == true)
        expect(!manager.fileExists(atPath: desktop + "/later.txt"))
    }

    test("File tool: the version before a change is kept, and comes back when saving fails")
    {
        put("keep me", desktop + "/kept.txt")
        let easy = FileSettings(on: true, folders: [desktop], saveWithoutAsking: true)
        guard let emptied = plan("edit_file", "kept.txt", ["old_text": .string("keep me"), "new_text": .string("")]).plan else { expect(false); return }
        expect(!run(emptied, easy).isError)
        expectEqual(text(desktop + "/kept.txt"), "")
        expect(inBin("keep me"), "an emptied file was not kept")
        put("old one", desktop + "/taken2.txt")
        guard let write = plan("write_file", "taken2.txt", ["content": .string("mine")]).plan else { expect(false); return }
        let blocked = FileTools.run(write, settings: easy, limitTokens: 2000, home: home, forbidden: own) { let place = try bin($0); put("quick", $0); return place }
        expect(blocked.isError && blocked.text.contains("in the Trash"), blocked.text)
        expectEqual(text(desktop + "/taken2.txt"), "quick")
        put("still here", desktop + "/stays.txt")
        guard let refused = plan("write_file", "stays.txt", ["content": .string("mine")]).plan else { expect(false); return }
        struct No: Error {}
        expect(FileTools.run(refused, settings: easy, limitTokens: 2000, home: home, forbidden: own) { _ in throw No() }.isError)
        expectEqual(text(desktop + "/stays.txt"), "still here")
        expect(!((try? manager.contentsOfDirectory(atPath: desktop)) ?? []).contains { $0.hasPrefix(".localise-") }, "a draft was left behind")
    }

    test("File tool: marks on a file stay, and locked files and programs are always asked about")
    {
        let easy = FileSettings(on: true, folders: [desktop], saveWithoutAsking: true)
        let file = desktop + "/run.command"
        put("echo one\n", file)
        setxattr(file, "com.apple.quarantine", "0081;0;Test;", 12, 0, 0)
        chmod(file, 0o755)
        guard let edit = plan("edit_file", "run.command", ["old_text": .string("one"), "new_text": .string("two")]).plan else { expect(false); return }
        expect(edit.mustAsk(easy))
        expectEqual(FileReview(edit).canAlways, false)
        expect(!run(edit, easy).isError)
        expect(getxattr(file, "com.apple.quarantine", nil, 0, 0, 0) > 0, "the download mark was lost")
        put("x", desktop + "/locked.txt")
        chmod(desktop + "/locked.txt", 0o444)
        expectEqual(plan("write_file", "locked.txt", ["content": .string("y")]).plan?.mustAsk(easy), true)
        expectEqual(plan("read_file", "locked.txt").plan?.mustAsk(easy), false)
        expectEqual(plan("make_folder", "Fresh").plan.map { FileReview($0).canAlways }, false)
        expectEqual(plan("write_file", "Fresh/a.txt", ["content": .string("y")]).plan.map { FileReview($0).note }, "A new file, in a new folder.")
    }

    test("File tool: anyone's Library is asked about, and a folder chosen inside one is not")
    {
        put("k", home + "/Backup/Users/me/Library/keys.json")
        let wide = FileSettings(on: true, folders: [home + "/Backup"])
        expectEqual(plan("read_file", ["path": .string(home + "/Backup/Users/me/Library/keys.json")], wide).plan?.mustAsk(wide), true)
        let inside = FileSettings(on: true, folders: [home + "/Library/LaunchAgents"])
        expectEqual(plan("list_folder", ["path": .string(home + "/Library/LaunchAgents")], inside).plan?.mustAsk(inside), false)
        let whole = FileSettings(on: true, folders: [home + "/Library"])
        expectEqual(plan("list_folder", ["path": .string(home + "/Library")], whole).plan?.mustAsk(whole), true)
    }

    test("File tool: changes are made byte for byte")
    {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        put(family, desktop + "/family.txt")
        expect(plan("edit_file", "family.txt", ["old_text": .string("\u{200D}"), "new_text": .string("x")]).problem?.contains("more than once") == true)
        put("\u{FEFF}one\r\ntwo\r\nthree\r\n", desktop + "/windows.txt")
        expect(plan("read_file", "windows.txt").plan.map { run($0, settings).text }?.hasPrefix("one") == true)
        guard let edit = plan("edit_file", "windows.txt", ["old_text": .string("one\ntwo"), "new_text": .string("1\n2")]).plan else { expect(false); return }
        expect(!run(edit, settings).isError)
        expectEqual((try? Data(contentsOf: URL(fileURLWithPath: desktop + "/windows.txt"))), Data("\u{FEFF}1\r\n2\r\nthree\r\n".utf8))
    }

    test("File tool: characters that draw nothing are shown, and one long character cannot fill the context")
    {
        for blank in ["\u{3164}", "\u{115F}", "\u{2800}", "\u{034F}", "\u{E0101}", "a\u{FE0F}"] { expect(ArgumentReview.reveal(blank).found, String(blank.unicodeScalars.last!.value, radix: 16)) }
        expect(!ArgumentReview.reveal("\u{2764}\u{FE0F} caf\u{E9}").found)
        expect(plan("write_file", "\u{3164}", ["content": .string("x")]).plan == nil)
        put("a" + String(repeating: "\u{0301}", count: 200_000), desktop + "/marks.txt")
        let read = plan("read_file", "marks.txt").plan.map { run($0, settings).text } ?? ""
        expect((1...20_000).contains(read.unicodeScalars.count), "\(read.unicodeScalars.count)")
    }

    test("File tool: folders, pipes and files that are not text are turned away")
    {
        mkfifo(desktop + "/pipe", 0o644)
        try? Data([0x50, 0x4B, 0, 1]).write(to: URL(fileURLWithPath: desktop + "/zip.zip"))
        expect(plan("read_file", "pipe").plan == nil)
        expect(plan("write_file", "pipe", ["content": .string("x")]).plan == nil)
        expect(plan("read_file", "zip.zip").problem?.contains("plain text") == true)
        expect(plan("read_file", desktop).problem?.contains("list_folder") == true)
        expect(plan("write_file", desktop, ["content": .string("x")]).plan == nil)
        expect(plan("write_file", "New/", ["content": .string("x")]).plan == nil)
        expect(plan("write_file", "x.txt").problem?.contains("content") == true)
        expect(plan("make_folder", "list.txt").plan == nil)
    }

    test("File tool: a folder inside one that is there is not added twice, and a wider one takes its place")
    {
        var chosen = FileSettings()
        expect(chosen.add(URL(fileURLWithPath: desktop)))
        expect(!chosen.add(URL(fileURLWithPath: desktop + "/.hidden")))
        expect(chosen.add(URL(fileURLWithPath: home + "/Desktopper")))
        expectEqual(chosen.folders.count, 2)
        expect(chosen.add(URL(fileURLWithPath: home)))
        expectEqual(chosen.folders, [home])
        var saved = ToolSettings()
        saved.files = chosen
        let file = made.appendingPathComponent("tools.json")
        saved.save(to: file)
        expectEqual(ToolSettings.load(from: file), saved)
        put("{\"resultLimitTokens\": 500}", file.path) //Written by an older version
        expectEqual(ToolSettings.load(from: file).files, FileSettings())
        expectEqual(ToolSettings.load(from: file).resultLimitTokens, 500)
    }

    test("File tool: what the user is shown is the file, the text and what happens to the old one")
    {
        put("old", desktop + "/shown.txt")
        let review = plan("write_file", "shown.txt", ["content": .string("new\u{200B}")]).plan.map(FileReview.init)
        expectEqual(review?.title, "Replace this file?")
        expectEqual(review?.path, desktop + "/shown.txt")
        expect(review?.note.contains("Trash") == true)
        expectEqual(review?.pieces.first?.text, "new<U+200B>")
        expectEqual(review?.warnings.count, 1)
        expectEqual(review?.canAlways, true)
    }
}

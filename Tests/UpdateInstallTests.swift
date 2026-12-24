import Foundation

//Small pretend apps with an ad hoc signature. A word in Info.plist stands for the team
private struct Workbench
{
    let folder = temporaryFolder("update")
    let rules = UpdateRules(image: "identifier \"our-image\"", app: "identifier \"test.localise\" and info[Team] = \"ours\"")
    var app: URL { folder.appendingPathComponent("Applications/Localise.app", isDirectory: true) }
    var work: URL { folder.appendingPathComponent("data/update", isDirectory: true) }

    init() throws
    {
        try make(app, version: "0.4")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    @discardableResult
    static func run(_ program: String, _ arguments: [String]) -> Int32
    {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    func make(_ app: URL, version: String, team: String = "ours", id: String = "test.localise", signed: Bool = true) throws
    {
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        for part in ["MacOS", "Resources"] { try FileManager.default.createDirectory(at: contents.appendingPathComponent(part), withIntermediateDirectories: true) }
        let program = contents.appendingPathComponent("MacOS/Localise")
        try FileManager.default.copyItem(atPath: "/bin/sleep", toPath: program.path)
        try Data("changes in \(version)".utf8).write(to: contents.appendingPathComponent("Resources/CHANGES.md"))
        let list = ["CFBundleExecutable": "Localise", "CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleShortVersionString": version, "Team": team]
        try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        Workbench.run("/usr/bin/codesign", signed ? ["--force", "--sign", "-", app.path] : ["--remove-signature", program.path])
    }

    //The image as it would be on GitHub, already downloaded
    func release(_ version: String = "0.5", team: String = "ours", id: String = "test.localise", signed: Bool = true, image: String = "our-image", says: String? = nil,
                 change: (URL) throws -> Void = { _ in }) throws -> UpdateInstall
    {
        let source = folder.appendingPathComponent("source-\(UUID().uuidString)", isDirectory: true)
        let new = source.appendingPathComponent("Localise.app", isDirectory: true)
        try make(new, version: version, team: team, id: id, signed: signed)
        try change(new)
        var install = UpdateInstall(app: app, file: ReleaseFile(url: URL(string: "https://example.com")!, bytes: 1, sha256: ""), version: AppVersion(says ?? version)!,
                                    current: AppVersion("0.4")!, rules: rules, work: work)
        try? FileManager.default.removeItem(at: install.image)
        Workbench.run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-hfs", "-default-volume-name", "Localise test", "-o", install.image.path, source.path])
        Workbench.run("/usr/bin/codesign", ["--sign", "-", "--identifier", image, install.image.path])
        install.file = ReleaseFile(url: install.file.url, bytes: Int64(ModelPaths.fileSize(install.image) ?? 0), sha256: try RunningSHA256.ofFile(install.image) ?? "")
        return install
    }

    var installed: String? { version(app) }
    func version(_ app: URL) -> String? { (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"]) as? String }

    var beside: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: app.deletingLastPathComponent().path)) ?? []).filter { $0 != "Localise.app" } }
    var mounted: Bool
    {
        var inside = stat(), outside = stat()
        return stat(work.appendingPathComponent("image").path, &inside) == 0 && stat(work.path, &outside) == 0 && inside.st_dev != outside.st_dev
    }

    func problem(_ body: () throws -> Void) -> UpdateProblem?
    {
        do { try body() }
        catch { return error as? UpdateProblem }
        return nil
    }

    func done() { try? FileManager.default.removeItem(at: folder) }
}

func runUpdateInstallTests() async
{
    test("Install: a good update is copied beside the app, checked and swapped in, and the old one is kept")
    {
        let bench = try Workbench()
        defer { bench.done() }
        let install = try bench.release()
        let fresh = try install.prepare()
        expect(bench.installed == "0.4" && bench.version(fresh) == "0.5" && !bench.mounted, "nothing is changed until the swap")
        let rights = try FileManager.default.attributesOfItem(atPath: fresh.deletingLastPathComponent().path)[.posixPermissions] as? Int
        expectEqual(rights, 0o700, "nobody else can reach the copy")
        try install.swap(fresh)
        expect(bench.installed == "0.5" && bench.version(fresh) == "0.4")
        expect(UpdateRules.signed(bench.app, by: bench.rules.app) != nil)
        UpdateInstall.tidy(app: bench.app, work: bench.work)
        expect(bench.installed == "0.5" && bench.beside.isEmpty && !FileManager.default.fileExists(atPath: bench.work.path), "the new one clears up")
    }

    test("Install: anything that is not ours, not whole or not newer is refused and leaves the app alone")
    {
        let bench = try Workbench()
        defer { bench.done() }
        func refused(_ what: String, _ wanted: UpdateProblem, _ install: UpdateInstall, line: Int = #line)
        {
            expectEqual(bench.problem { _ = try install.prepare() }, wanted, what, line: line)
            expect(bench.installed == "0.4" && bench.beside.isEmpty && !bench.mounted, what + ": nothing is left behind", line: line)
        }
        refused("another team", .notOurs, try bench.release(team: "theirs"))
        refused("another app of ours", .notOurs, try bench.release(id: "test.other"))
        refused("not signed", .notOurs, try bench.release(signed: false))
        refused("the image is signed by somebody else", .notOurs, try bench.release(image: "their-image"))
        refused("a file was changed after signing", .notOurs, try bench.release { try Data("other".utf8).write(to: $0.appendingPathComponent("Contents/Resources/CHANGES.md")) })
        refused("a file was added after signing", .notOurs, try bench.release { try Data("other".utf8).write(to: $0.appendingPathComponent("Contents/Resources/more")) })
        refused("the program was changed", .notOurs, try bench.release
        {
            let program = $0.appendingPathComponent("Contents/MacOS/Localise")
            var bytes = try Data(contentsOf: program)
            bytes[bytes.count / 4] ^= 0xFF
            try bytes.write(to: program)
        })
        refused("older", .wrongVersion, try bench.release("0.3"))
        refused("the same", .wrongVersion, try bench.release("0.4"))
        refused("an older one with a newer name", .wrongVersion, try bench.release("0.3", says: "0.5"))
        refused("newer, but not the one offered", .wrongVersion, try bench.release("0.6", says: "0.5"))
        refused("a link in place of the app", .wouldNotOpen, try bench.release
        {
            try FileManager.default.removeItem(at: $0)
            try FileManager.default.createSymbolicLink(at: $0, withDestinationURL: bench.app)
        })
        let cut = try bench.release()
        let handle = try FileHandle(forWritingTo: cut.image)
        try handle.truncate(atOffset: UInt64(cut.file.bytes / 2))
        try handle.close()
        refused("half downloaded", .wrongFile, cut)
        try FileManager.default.removeItem(at: cut.image)
        refused("gone", .wrongFile, cut)
    }

    test("Install: a copy that is changed between the check and the swap does not get in")
    {
        let bench = try Workbench()
        defer { bench.done() }
        var install = try bench.release()
        let fresh = try install.prepare()
        install.checked = { try? Data("other".utf8).write(to: fresh.appendingPathComponent("Contents/Resources/more")) }
        expectEqual(bench.problem { try install.swap(fresh) }, .notOurs, "swapped in, seen, and swapped back")
        expect(bench.installed == "0.4" && bench.version(fresh) == "0.5")
        install.checked = {}
        try FileManager.default.removeItem(at: fresh.appendingPathComponent("Contents/Resources/more"))
        try Data("other".utf8).write(to: fresh.appendingPathComponent("Contents/Resources/CHANGES.md"))
        expectEqual(bench.problem { try install.swap(fresh) }, .notOurs)
        expect(bench.installed == "0.4")

        //Another app put there instead
        try FileManager.default.removeItem(at: fresh)
        try bench.make(fresh, version: "0.5", team: "theirs")
        expectEqual(bench.problem { try install.swap(fresh) }, .notOurs)
        expectEqual(bench.installed, "0.4")

        //When even the old one cannot go back, it is never cleared up
        try FileManager.default.moveItem(at: bench.app, to: bench.folder.appendingPathComponent("moved.app"))
        if case .notPutBack = bench.problem({ try install.putBack(fresh) }) {} else { expect(false, "it says so") }
        UpdateInstall.tidy(app: bench.app, work: bench.work)
        expect(FileManager.default.fileExists(atPath: fresh.path))
    }

    test("Install: killed half way, there is always a whole app in place, and the next start clears up")
    {
        let bench = try Workbench()
        defer { bench.done() }
        let install = try bench.release()
        //While it was copying, with the image still open
        _ = try install.prepare()
        Workbench.run("/usr/bin/hdiutil", ["attach", install.image.path, "-readonly", "-nobrowse", "-mountpoint", bench.work.appendingPathComponent("image").path])
        expect(bench.mounted && bench.installed == "0.4" && bench.beside.count == 1)
        UpdateInstall.tidy(app: bench.app, work: bench.work)
        expect(!bench.mounted && bench.installed == "0.4" && bench.beside.isEmpty && !FileManager.default.fileExists(atPath: bench.work.path))
        //Only a folder of an update, next to this app, is ever removed
        let other = bench.folder.appendingPathComponent("Applications/Mine", isDirectory: true)
        let far = bench.folder.appendingPathComponent("\(UpdateInstall.BESIDE)x", isDirectory: true)
        for path in [other, far, bench.app]
        {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: bench.work, withIntermediateDirectories: true)
            try path.path.write(to: bench.work.appendingPathComponent("beside.txt"), atomically: true, encoding: .utf8)
            UpdateInstall.tidy(app: bench.app, work: bench.work)
            expect(FileManager.default.fileExists(atPath: path.path), path.lastPathComponent)
        }
    }

    await asyncTest("Install: the old copy waits for the app to close, and comes back if the new one does not start")
    {
        let bench = try Workbench()
        defer { bench.done() }
        let install = try bench.release()
        let fresh = try install.prepare()
        try install.swap(fresh)
        func finish(running: Bool, starts: Bool, after parent: pid_t = 99_999_999) -> (UpdateFinish.Outcome, opened: [String])
        {
            var opened: [String] = []
            let finish = UpdateFinish(app: bench.app, old: fresh, open:
            {
                opened.append(bench.version($0) ?? "")
                if starts { UpdateInstall.tidy(app: bench.app, work: bench.work) }
            }, isRunning: { _ in running }, toQuit: 0.3, toStart: 0.3)
            return (finish.run(after: parent), opened)
        }
        let early = finish(running: false, starts: false, after: getpid())
        expect(early.0 == .nothingDone && early.opened.isEmpty, "the app never closed")
        let back = finish(running: false, starts: false)
        expect(back.0 == .putBack && back.opened == ["0.5", "0.4"] && bench.installed == "0.4", "\(back)")
        try install.swap(fresh)
        let good = finish(running: false, starts: true)
        expect(good.0 == .started && good.opened == ["0.5"] && bench.installed == "0.5" && bench.beside.isEmpty, "\(good)")
    }

    test("Install: a running app is known by its place")
    {
        let bench = try Workbench()
        defer { bench.done() }
        expect(!UpdateFinish(app: bench.app, old: bench.app).isRunning(bench.app))
        let process = Process()
        process.executableURL = bench.app.appendingPathComponent("Contents/MacOS/Localise")
        process.arguments = ["20"]
        try process.run()
        defer { process.terminate() }
        expect(UpdateFinish(app: bench.app, old: bench.app).isRunning(bench.app))
    }

    test("Install: a place that cannot be changed and a full disk are told before anything is downloaded")
    {
        let bench = try Workbench()
        defer { bench.done() }
        var install = UpdateInstall(app: bench.app, file: ReleaseFile(url: URL(string: "https://example.com")!, bytes: 1000, sha256: ""), version: AppVersion("0.5")!, rules: bench.rules, work: bench.work)
        expectEqual(install.obstacle(free: { _ in 1 << 40 }), nil)
        if case .noRoom = install.obstacle(free: { _ in 1000 }) {} else { expect(false, "a full disk") }
        let parent = bench.app.deletingLastPathComponent().path
        chmod(parent, 0o500)
        expectEqual(install.obstacle(), .noPermission)
        chmod(parent, 0o700)
        for place in ["/System/Applications/Calculator.app", "/private/var/folders/x/AppTranslocation/y/d/Localise.app", bench.folder.appendingPathComponent("Localise").path]
        {
            install.app = URL(fileURLWithPath: place)
            expectEqual(install.obstacle(), .notInstalled, place)
        }
    }

    await asyncTest("Install: a download is checked against the size and sum GitHub gives")
    {
        guard let server = StubServer(script: "stub_releases.py", arguments: []) else { return expect(false, "the pretend GitHub started") }
        defer { server.stop() }
        setenv("LOCALISE_RELEASES", "http://127.0.0.1:\(server.port)/", 1)
        defer { unsetenv("LOCALISE_RELEASES") }
        guard let file = await ReleaseFeed.fetch()?.first?.file else { return expect(false, "the size and sum") }
        let folder = temporaryFolder("update")
        defer { try? FileManager.default.removeItem(at: folder) }
        func fetch(_ bytes: Int64, _ sum: String) async -> DownloadState
        {
            let job = DownloadJob(url: URL(string: "http://127.0.0.1:\(server.port)/image")!, destination: folder.appendingPathComponent("\(UUID().uuidString).dmg"), expectedBytes: bytes, expectedSHA256: sum)
            job.start(); await job.settle()
            return job.state
        }
        let good = await fetch(file.bytes, file.sha256), other = await fetch(file.bytes, String(repeating: "0", count: 64)), longer = await fetch(file.bytes + 1, file.sha256)
        expectEqual(good, .finished)
        if case .failed(let reason) = other { expect(reason.contains("damaged") && !reason.contains("Hugging Face"), reason) } else { expect(false, "\(other)") }
        if case .failed = longer {} else { expect(false, "\(longer)") }
    }

    test("Install: without a Developer ID nothing is offered, and the real rules make sense to macOS")
    {
        expect(UpdateRules.ofThisCopy() == nil)
        let rules = UpdateRules.team("ABCDE12345")
        for rule in [rules.app, rules.image, UpdateRules.DEVELOPER_ID]
        {
            var made: SecRequirement?
            expectEqual(SecRequirementCreateWithString(rule as CFString, [], &made), errSecSuccess, rule)
        }
        expect(UpdateRules.signed(URL(fileURLWithPath: "/System/Applications/Calculator.app"), by: rules.app) == nil)
        expect(UpdateRules.signed(URL(fileURLWithPath: "/System/Applications/Calculator.app"), by: "anchor apple") != nil, "a real app can be checked")
    }
}

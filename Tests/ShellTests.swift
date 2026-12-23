import Foundation
import CoreGraphics

func runShellTests()
{
    let minimum = CGSize(width: 1100, height: 660)
    let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1079)

    test("Window: a frame that is fully on the screen comes back unchanged")
    {
        let frame = CGRect(x: 120, y: 90, width: 1360, height: 860)
        expectEqual(WindowMemory.fitted(frame, screens: [laptop], minimum: minimum), frame)
    }

    test("Window: a frame hanging off the edge is moved back on to the screen")
    {
        let fitted = WindowMemory.fitted(CGRect(x: 1000, y: -300, width: 1360, height: 860), screens: [laptop], minimum: minimum)
        expectEqual(fitted, CGRect(x: 368, y: 0, width: 1360, height: 860))
    }

    test("Window: a frame from a bigger screen is shrunk to fit this one")
    {
        let fitted = WindowMemory.fitted(CGRect(x: 200, y: 100, width: 2400, height: 1300), screens: [laptop], minimum: minimum)
        expectEqual(fitted, CGRect(x: 0, y: 0, width: 1728, height: 1079))
    }

    test("Window: a frame smaller than the app allows is grown to the minimum")
    {
        let fitted = WindowMemory.fitted(CGRect(x: 50, y: 50, width: 400, height: 300), screens: [laptop], minimum: minimum)
        expectEqual(fitted, CGRect(x: 50, y: 50, width: 1100, height: 660))
    }

    test("Window: a frame on a screen that was unplugged gives nil, and the better of two screens wins")
    {
        let second = CGRect(x: 1728, y: 0, width: 2560, height: 1415)
        let onSecond = CGRect(x: 2000, y: 200, width: 1360, height: 860)
        expect(WindowMemory.fitted(onSecond, screens: [laptop], minimum: minimum) == nil)
        expectEqual(WindowMemory.fitted(onSecond, screens: [laptop, second], minimum: minimum), onSecond)
        //Mostly on the second screen, so it moves fully onto it
        let straddling = CGRect(x: 1600, y: 200, width: 1360, height: 860)
        expectEqual(WindowMemory.fitted(straddling, screens: [laptop, second], minimum: minimum)?.minX, 1728)
    }

    test("Window: saved and read back, and a file with fields missing still loads")
    {
        let folder = temporaryFolder("window")
        let file = folder.appendingPathComponent("window.json")
        expectEqual(WindowMemory.load(from: file), WindowMemory())
        var memory = WindowMemory()
        expect(memory.frame == nil)
        memory.frame = CGRect(x: 10, y: 20, width: 1200, height: 700)
        memory.showChatList = false
        memory.save(to: file)
        expectEqual(WindowMemory.load(from: file), memory)
        expectEqual(WindowMemory.load(from: file).frame, CGRect(x: 10, y: 20, width: 1200, height: 700))

        try? Data("{\"x\": 5}".utf8).write(to: file)
        let partial = WindowMemory.load(from: file)
        expect(partial.frame == nil, "half a frame is no frame")
        expect(partial.showChatList)
        try? Data("not json".utf8).write(to: file)
        expectEqual(WindowMemory.load(from: file), WindowMemory())
    }

    test("One copy: the second taker is told who holds the lock, and can take it once the first lets go")
    {
        let file = temporaryFolder("lock").appendingPathComponent("deeper/app.lock")
        var first: CopyLock?
        if case .taken(let lock) = CopyLock.take(file: file, processID: 4242) { first = lock }
        expect(first != nil, "the first copy takes the lock")

        if case .heldBy(let holder) = CopyLock.take(file: file, processID: 5555) { expectEqual(holder, 4242) }
        else { expect(false, "the second copy must be refused") }
        //Being refused must not change the holder's process id
        if case .heldBy(let holder) = CopyLock.take(file: file, processID: 6666) { expectEqual(holder, 4242) }
        else { expect(false, "the third copy must be refused") }

        first = nil
        if case .taken = CopyLock.take(file: file, processID: 5555) {}
        else { expect(false, "the lock is free once the holder is gone") }
    }

    test("One copy: a folder that cannot be made gives 'unavailable' instead of a lock")
    {
        if case .unavailable = CopyLock.take(file: URL(fileURLWithPath: "/dev/null/nowhere/app.lock")) {}
        else { expect(false, "expected unavailable") }
    }
}

func runDataMoveTests()
{
    let files = FileManager.default
    func scratch(_ body: (URL, URL) -> Void)
    {
        let top = files.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
        defer { try? files.removeItem(at: top) }
        let old = top.appendingPathComponent("Old")
        try? files.createDirectory(at: old.appendingPathComponent("models/maker"), withIntermediateDirectories: true)
        try? Data("weights".utf8).write(to: old.appendingPathComponent("models/maker/a.gguf"))
        body(old, top.appendingPathComponent("New"))
    }
    func model(in folder: URL) -> String? { try? String(contentsOf: folder.appendingPathComponent("models/maker/a.gguf"), encoding: .utf8) }

    test("A new name: the old data folder is taken over whole")
    {
        scratch
        { old, new in
            expectEqual(DataMove.takeOver(from: old, to: new), .moved)
            expectEqual(model(in: new), "weights")
            expect(!files.fileExists(atPath: old.path), "nothing is left under the old name")
            expectEqual(DataMove.takeOver(from: old, to: new), .nothingToDo, "and only once")
        }
    }

    test("A new name: empty folders under the new name do not stop it, anything else does")
    {
        scratch
        { old, new in
            try? files.createDirectory(at: new.appendingPathComponent("conversations"), withIntermediateDirectories: true)
            try? Data("1".utf8).write(to: new.appendingPathComponent("app.lock"))
            expectEqual(DataMove.takeOver(from: old, to: new), .moved)
            expectEqual(model(in: new), "weights")
        }
        scratch
        { old, new in
            try? files.createDirectory(at: new, withIntermediateDirectories: true)
            try? Data("{}".utf8).write(to: new.appendingPathComponent("settings.json"))
            expectEqual(DataMove.takeOver(from: old, to: new), .nothingToDo)
            expectEqual(model(in: old), "weights", "the old folder is untouched")
            expect(files.fileExists(atPath: new.appendingPathComponent("settings.json").path))
        }
    }

    test("A new name: the folder is left alone while the old app is open")
    {
        scratch
        { old, new in
            guard case .taken(let lock) = CopyLock.take(file: old.appendingPathComponent("app.lock"), processID: 4242) else { expect(false, "no lock"); return }
            expectEqual(DataMove.takeOver(from: old, to: new), .oldCopyRunning(4242))
            expectEqual(model(in: old), "weights")
            expect(!files.fileExists(atPath: new.path))
            withExtendedLifetime(lock) {}
        }
    }
}

func runPanelTests()
{
    test("a wide window shows both side panels")
    {
        let layout = PanelLayout()
        expect(layout.shows(.sidebar))
        expect(layout.shows(.inspector))
    }

    test("going narrow keeps the sidebar and puts the chat settings away")
    {
        var layout = PanelLayout()
        layout.setNarrow(true)
        expect(layout.shows(.sidebar))
        expect(!layout.shows(.inspector))
    }

    test("going narrow with the sidebar hidden keeps the inspector")
    {
        var layout = PanelLayout(wantsSidebar: false)
        layout.setNarrow(true)
        expect(!layout.shows(.sidebar))
        expect(layout.shows(.inspector))
    }

    test("in a narrow window opening one panel closes the other")
    {
        var layout = PanelLayout()
        layout.setNarrow(true)
        layout.toggle(.inspector)
        expect(layout.shows(.inspector))
        expect(!layout.shows(.sidebar))
        layout.toggle(.sidebar)
        expect(layout.shows(.sidebar))
        expect(!layout.shows(.inspector))
        layout.toggle(.sidebar)
        expect(!layout.shows(.sidebar))
        expect(!layout.shows(.inspector))
    }

    test("away from the chat the sidebar is not kept out by the chat settings")
    {
        var layout = PanelLayout()
        layout.setNarrow(true)
        layout.toggle(.inspector)
        expect(!layout.shows(.sidebar))
        layout.besideChat = false
        expect(layout.shows(.sidebar))
        expect(!layout.shows(.inspector), "they belong to a chat")
        layout.toggle(.sidebar)
        expect(!layout.shows(.sidebar), "one press hides it")
        layout.toggle(.sidebar)
        expect(layout.shows(.sidebar))
        layout.setNarrow(false)
        expect(layout.shows(.sidebar))
        layout.toggle(.sidebar)
        expect(!layout.shows(.sidebar), "and in a wide window as well")
        layout.besideChat = true
        expect(layout.shows(.inspector), "beside a chat they are as they were")
    }

    test("the wide choices come back after a narrow spell")
    {
        var layout = PanelLayout()
        layout.setNarrow(true)
        layout.toggle(.sidebar)
        expect(layout.wantsSidebar)
        expect(layout.wantsInspector)
        layout.setNarrow(false)
        expect(layout.shows(.sidebar))
        expect(layout.shows(.inspector))
    }

    test("a wide toggle changes the remembered choice")
    {
        var layout = PanelLayout()
        layout.toggle(.inspector)
        expect(!layout.wantsInspector)
        expect(layout.shows(.sidebar))
        layout.setNarrow(true)
        layout.setNarrow(false)
        expect(!layout.shows(.inspector))
    }
}

func runSetupTests()
{
    func engine(_ id: String, arch: String, server: String = "bin/llama-server") -> Engine
    {
        let manifest = EngineManifest(id: id, arch: arch, backend: "cpu", llamaCppVersion: nil, server: server, env: nil,
                                      defaultArgs: nil, gpu: nil, notes: nil)
        return Engine(manifest: manifest, folder: URL(fileURLWithPath: "/engines/\(id)"))
    }

    test("Setup: with no engine folders at all the first step is an engine, and the reason says none was found")
    {
        let step = SetupStep.next(engines: [], arch: "x86_64", hasEngine: false, modelCount: 3, downloading: false)
        guard case .needsEngine(let reason) = step else { expect(false, "expected needsEngine"); return }
        expect(reason.contains("None was found"), reason)
    }

    test("Setup: an engine for the other kind of processor is named, with both kinds in plain words")
    {
        let step = SetupStep.next(engines: [engine("macos-arm64-metal", arch: "arm64")], arch: "x86_64", hasEngine: false,
                                  modelCount: 0, downloading: false)
        guard case .needsEngine(let reason) = step else { expect(false, "expected needsEngine"); return }
        expect(reason.contains("Intel processor"), reason)
        expect(reason.contains("macos-arm64-metal (Apple silicon)"), reason)
    }

    test("Setup: an engine for this processor whose server file is missing says where it was expected")
    {
        let engines = [engine("macos-arm64-metal", arch: "arm64"), engine("macos-x86_64-vulkan", arch: "x86_64", server: "/opt/somewhere/llama-server")]
        let step = SetupStep.next(engines: engines, arch: "x86_64", hasEngine: false, modelCount: 0, downloading: false, isProgram: { _ in false })
        expectEqual(step, .needsEngine("The engine macos-x86_64-vulkan expects llama-server at /opt/somewhere/llama-server, and it is not there."))
    }

    test("Setup: with an engine the next step is a model, unless one is on its way or already here")
    {
        let engines = [engine("macos-x86_64-vulkan", arch: "x86_64")]
        expectEqual(SetupStep.next(engines: engines, arch: "x86_64", hasEngine: true, modelCount: 0, downloading: false), .needsModel)
        expectEqual(SetupStep.next(engines: engines, arch: "x86_64", hasEngine: true, modelCount: 0, downloading: true), .ready)
        expectEqual(SetupStep.next(engines: engines, arch: "x86_64", hasEngine: true, modelCount: 1, downloading: false), .ready)
    }
}

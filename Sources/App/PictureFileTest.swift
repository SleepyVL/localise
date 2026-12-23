import AppKit
import UniformTypeIdentifiers

//Run with: LOCALISE_HOME=<empty folder> Localise --self-test picture-file <path to Tests/stub_file_server.py>

@MainActor
enum PictureFileTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    static func run(_ state: AppState, script: String) async
    {
        await clipboard()

        let home = AppInfo.dataFolder
        let hub = home.appendingPathComponent("hub"), log = home.appendingPathComponent("requests.log")
        let (seer, lacking) = ("stub/Seer-GGUF", "models/stub/Seer-GGUF/Seer-Q4_K_M.gguf")
        SnapshotFixture.writeSeeing(hub.appendingPathComponent(seer), model: "Seer-Q4_K_M.gguf", reader: "mmproj-BF16.gguf")
        SnapshotFixture.writeSeeing(hub.appendingPathComponent(seer), model: "Seer-Q8_0.gguf", reader: "mmproj-F32.gguf")
        SnapshotFixture.writeSeeing(hub.appendingPathComponent("stub/Gazer-GGUF"), model: "Gazer-Q4_K_M.gguf", reader: "mmproj-F16.gguf")
        SnapshotFixture.writeSeeing(home.appendingPathComponent(lacking).deletingLastPathComponent(), model: "Seer-Q4_K_M.gguf", reader: nil)
        SnapshotFixture.writeSeeing(home.appendingPathComponent("models/imported/Private-Notes"), model: "Private-Notes-Q4_K_M.gguf", reader: nil)

        let server = Process(), output = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script, "--hub", hub.path, log.path]
        server.standardOutput = output
        do { try server.run() } catch { return check(false, "the stand-in for Hugging Face started: \(error.localizedDescription)") }
        defer { server.terminate() }
        let ready = await Task.detached { String(data: output.fileHandleForReading.availableData, encoding: .utf8) ?? "" }.value
        guard let port = ready.split(separator: " ").last.flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return check(false, "the stand-in said: \(ready)") }
        setenv("LOCALISE_HF_HOST", "http://127.0.0.1:\(port)", 1)
        func requests() -> String { (try? String(contentsOf: log, encoding: .utf8)) ?? "" }

        state.refreshModels()
        guard let model = state.models.first(where: { $0.fileName == "Seer-Q4_K_M.gguf" }),
              let imported = state.models.first(where: { $0.publisher == "imported" }) else { return check(false, "the sample models are listed: \(state.models.map(\.id))") }
        check(ModelAbilities(model).vision == .fileMissing, "the model is known to lack its picture file")
        await state.lookForPictureFile(imported)
        check(state.pictureOffer(for: imported) == nil && !requests().contains("Private"), "nobody is asked about a model of your own")
        await state.lookForPictureFile(model)
        guard case .file(let file)? = state.pictureOffer(for: model) else { return check(false, "a picture file is offered: \(String(describing: state.pictureOffer(for: model)))") }
        check(file.name == "mmproj-BF16.gguf" && file.size > 0, "the 16 bit one is offered: \(file.name), \(ByteText.string(file.size))")
        check(state.downloads.isEmpty && !requests().contains("resolve"), "and nothing is downloaded before a click")
        state.downloadPictureFile(for: model)
        check(await SelfTest.wait(20) { state.downloads.first?.state == .finished }, "it downloads: \(String(describing: state.downloads.first?.state))")
        check(await SelfTest.wait(5) { state.models.first { $0.id == model.id }?.pictureReader?.fileName == "mmproj-BF16.gguf" }, "and the model can see")

        let gazer = "stub/Gazer-GGUF"
        await state.loadFiles(repo: gazer)
        var info = state.repoInfo ?? HFRepoInfo(id: gazer)
        info.pipelineTag = "image-text-to-text"
        state.repoInfo = info
        guard let chosen = state.repoFiles.first else { return check(false, "Discover lists the model") }
        check(state.repoPictureFile?.name == "mmproj-F16.gguf", "Discover offers the picture file with it")
        state.withPictureFile = false
        state.downloadWithPictures(repo: gazer, file: chosen)
        check(await SelfTest.wait(20) { state.downloads.first?.state == .finished } && state.downloads.count == 2, "switched off, only the model is downloaded")
        state.withPictureFile = true
        state.downloadWithPictures(repo: gazer, file: chosen)
        check(await SelfTest.wait(20) { state.downloads.allSatisfy { $0.state == .finished } && state.models.contains { $0.fileName.hasPrefix("Gazer") && $0.pictureReader != nil } },
              "switched on, the picture file comes along")
    }

    //Its own clipboard, never the real one
    private static func clipboard() async
    {
        let board = NSPasteboard(name: NSPasteboard.Name("localise-self-test"))
        defer { board.releaseGlobally() }
        let data = SnapshotFixture.samplePicture()
        func names() -> [String] { PicturePasteboard.pictures(board).compactMap { (try? $0.prepare())?.name } }

        board.clearContents()
        board.setData(data, forType: .png)
        check(names() == ["Pasted picture"] && PicturePasteboard.hasPictures(board), "a copied picture is taken")
        board.clearContents()
        board.setString("words", forType: .string)
        board.setData(data, forType: .png)
        check(names().isEmpty && !PicturePasteboard.hasPictures(board), "words copied along with a picture of them stay words")

        let folder = AppInfo.dataFolder.appendingPathComponent("drop")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let picture = folder.appendingPathComponent("chart.png"), notes = folder.appendingPathComponent("notes.txt")
        try? data.write(to: picture)
        try? Data("notes".utf8).write(to: notes)
        board.clearContents()
        board.writeObjects([picture as NSURL, notes as NSURL])
        check(names() == ["chart.png"], "of copied files, only the pictures are read as pictures: \(names())")

        let dropped = await PictureDrop.read([NSItemProvider(object: picture as NSURL)]).compactMap { (try? $0.prepare())?.name }
        check(dropped == ["chart.png"], "a dropped file keeps its name: \(dropped)")
        let loose = NSItemProvider()
        loose.registerDataRepresentation(forTypeIdentifier: UTType.png.identifier, visibility: .all) { done in done(data, nil); return nil }
        check(await PictureDrop.read([loose]).count == 1, "a picture dragged out of a page is taken too")
    }
}

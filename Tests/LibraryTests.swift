import Foundation

func runModelPathTests()
{
    test("Paths: a name from the network can never point outside the models folder")
    {
        let root = temporaryFolder("paths").appendingPathComponent("models", isDirectory: true)
        let library = ModelLibrary(folder: root)
        let hostile: [(String, String)] = [
            ("../../etc", "passwd.gguf"),
            ("pub/repo", "../../../outside.gguf"),
            ("/etc/cron.d", "/etc/passwd.gguf"),
            ("pub/..", ".."),
            ("pub/repo/../../..", "x.gguf"),
            ("..\\..\\windows", "..\\..\\evil.gguf"),
            ("pub/repo", "sub/../../../../evil.gguf"),
            ("~/Library", "~root.gguf"),
            ("pub/\u{FF0E}\u{FF0E}/\u{FF0E}\u{FF0E}", "\u{2025}\u{2215}evil.gguf"), //Full-width dots, a two-dot leader and a division slash
            ("pub/re\u{0000}po", "na\u{0000}me.gguf"),
            ("pub/\u{202E}oper", "\u{202E}fugg.exe"), //Reverses the reading order
            ("pub/repo", ".hidden.gguf"),
            ("....//....//etc", "....//x.gguf"),
            (String(repeating: "../", count: 200), String(repeating: "../", count: 200) + "x.gguf"),
            ("", ""),
            (".", "."),
            ("pub/" + String(repeating: "a/", count: 60), "deep.gguf")
        ]
        for (repo, name) in hostile
        {
            let target = library.destination(repo: repo, fileName: name)
            expect(ModelPaths.isInside(target, folder: root), "\(repo.debugDescription) + \(name.debugDescription) gave \(target.path)")
            expect(library.contains(target), "and it is inside with links followed: \(target.path)")
            expect(!target.pathComponents.contains(".."), "no .. survives: \(target.path)")
            expect(!target.lastPathComponent.hasPrefix("."), "nothing hidden: \(target.lastPathComponent)")
            expect(target.pathComponents.count - root.pathComponents.count <= ModelPaths.MAX_FOLDERS + 1, "not too deep: \(target.path)")
            for piece in target.pathComponents.dropFirst(root.pathComponents.count)
            {
                expect(piece.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control && $0.properties.generalCategory != .format },
                       "no invisible characters in \(piece.debugDescription)")
            }
        }
        expectEqual(library.destination(repo: "pub/../../etc", fileName: "../x.gguf").path, root.path + "/pub/etc/x.gguf")
        expectEqual(library.destination(repo: "unsloth/Qwen4-35B-A3B-GGUF/UD-Q4_K_M", fileName: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf").path,
                    root.path + "/unsloth/Qwen4-35B-A3B-GGUF/UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "an ordinary name is left exactly as it is")
    }

    test("Paths: very long names are cut to fit, keep their ending and stay distinct")
    {
        let long = String(repeating: "x", count: 600)
        let one = ModelPaths.safeFileName(long + "-Q4_K_M.gguf")
        let two = ModelPaths.safeFileName(long + "-Q8_0.gguf")
        expect(one.utf8.count <= ModelPaths.MAX_FILE_BYTES, "\(one.utf8.count) bytes")
        expect(one.hasSuffix(".gguf"))
        expect(one != two, "two long names do not become the same file")
        expect((one + ".part.json").utf8.count <= 255, "the notes kept beside a partial file still fit")

        let first = ModelPaths.safeFileName(long + "-00001-of-00003.gguf")
        let third = ModelPaths.safeFileName(long + "-00003-of-00003.gguf")
        expectEqual(HuggingFace.splitPart(of: first)?.part, 1)
        expectEqual(HuggingFace.splitPart(of: third)?.total, 3)
        expectEqual(HuggingFace.splitPart(of: first)?.base, HuggingFace.splitPart(of: third)?.base)

        //Never cuts through the middle of a character
        let accented = ModelPaths.safeFileName(String(repeating: "é", count: 300) + ".gguf")
        expect(accented.utf8.count <= ModelPaths.MAX_FILE_BYTES && accented.hasSuffix(".gguf"))
        expect(String(data: Data(accented.utf8), encoding: .utf8) == accented)
        expect(ModelPaths.safeFolders(String(repeating: "y", count: 500) + "/repo")[0].utf8.count <= ModelPaths.MAX_FOLDER_BYTES)
    }

    test("Paths: a link planted in the models folder cannot lead a write or a delete out of it")
    {
        let folder = temporaryFolder("link-escape")
        let root = folder.appendingPathComponent("models", isDirectory: true)
        let outside = folder.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let library = ModelLibrary(folder: root)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("pub"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("pub/trap"), withDestinationURL: outside)

        let target = library.destination(repo: "pub/trap", fileName: "model-Q4_K_M.gguf")
        expect(ModelPaths.isInside(target, folder: root), "by its name it is inside")
        expect(!library.contains(target), "but the link leads out, and that is noticed")
        let file = HFModelFile(name: "model-Q4_K_M.gguf", quantisation: "Q4_K_M", parts: [HFFile(path: "model-Q4_K_M.gguf", size: 10)])
        expect(library.downloadSet(repo: "pub/trap", file: file) == nil, "so no download is set up there")

        //A model record that points outside is refused and the file is not touched
        let victim = outside.appendingPathComponent("precious.gguf")
        try FakeModel.gguf().write(to: victim)
        let forged = LocalModel(url: victim, publisher: "pub", repository: "trap", fileName: "precious.gguf", sizeBytes: 1, info: nil, parts: [victim])
        do
        {
            try library.delete(forged)
            expect(false, "the delete should have been refused")
        }
        catch
        {
            expectEqual(error as? LibraryError, .outsideLibrary)
        }
        expect(FileManager.default.fileExists(atPath: victim.path), "the file outside is still there")
        let viaLink = LocalModel(url: root.appendingPathComponent("pub/trap/precious.gguf"), publisher: "pub", repository: "trap",
                                 fileName: "precious.gguf", sizeBytes: 1, info: nil, parts: [root.appendingPathComponent("pub/trap/precious.gguf")])
        do
        {
            try library.delete(viaLink)
            expect(false, "the delete through the link should have been refused")
        }
        catch
        {
        }
        expect(FileManager.default.fileExists(atPath: victim.path))
    }

    test("Paths: only real repository names are put into an address")
    {
        expect(HuggingFace.isValidRepo("unsloth/Qwen4-35B-A3B-GGUF"))
        expect(HuggingFace.isValidRepo("a.b_c-d/e.f"))
        for bad in ["", "a", "a/b/c", "a/..", "../b", "a b/c", "a/b?x=1", "a/b#c", "a/%2e%2e", "a/b\u{202E}", "é/b", "a//b", "/a/b", "a/b/"]
        {
            expect(!HuggingFace.isValidRepo(bad), "\(bad.debugDescription) is not a repository name")
        }
        //Odd characters are escaped and cannot climb out of the repository's address
        let address = HuggingFace.downloadURL(repo: "a/b", path: "../../x y/m?#.gguf").absoluteString
        expectEqual(address, "https://huggingface.co/a/b/resolve/main/x%20y/m%3F%23.gguf?download=true")
        let library = ModelLibrary(folder: temporaryFolder("names"))
        let file = HFModelFile(name: "m.gguf", quantisation: "", parts: [HFFile(path: "m.gguf", size: 10)])
        expect(library.downloadSet(repo: "a/../b", file: file) == nil, "a download is not set up for a name Hugging Face could not have given")
        expect(library.downloadSet(repo: "a/b", file: file) != nil)
    }
}

func runLibraryTests()
{
    test("Library: a model fetched by hand shows as one whole model, and stray files are ignored")
    {
        let root = temporaryFolder("by-hand")
        let library = ModelLibrary(folder: root)
        let repo = root.appendingPathComponent("unsloth/Qwen4-35B-A3B-GGUF")
        let first = FakeModel.gguf(values: 3000, fileType: 15, seed: 1)
        let second = FakeModel.gguf(values: 1500, fileType: 15, seed: 2)
        try FakeModel.write(first, to: repo.appendingPathComponent("Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf"))
        try FakeModel.write(second, to: repo.appendingPathComponent("Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf"))
        try Data("log".utf8).write(to: repo.appendingPathComponent("dl-00001.log"))
        try Data("log".utf8).write(to: repo.appendingPathComponent("dl-00002.log"))
        try Data("notes".utf8).write(to: repo.appendingPathComponent("README.md"))
        try Data(count: 900).write(to: repo.appendingPathComponent("other-Q8_0.gguf.part")) //Half a download from another tool
        try Data(count: 900).write(to: repo.appendingPathComponent("other-Q8_0.gguf.crdownload"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("folder-named.gguf"), withIntermediateDirectories: true)
        try FakeModel.write(FakeModel.gguf(), to: repo.appendingPathComponent("mmproj-F16.gguf")) //A projector is not a model

        let all = library.scanAll()
        expectEqual(all.count, 1, "one model and nothing else: \(all.map { $0.fileName })")
        guard let model = all.first else { return }
        expectEqual(model.status, .ready)
        expectEqual(model.id, "unsloth/Qwen4-35B-A3B-GGUF/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf")
        expectEqual(model.url.lastPathComponent, "Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", "it loads by its first part")
        expectEqual(model.displayName, "Qwen4-35B-A3B-UD-Q4_K_M")
        expectEqual(model.parts.count, 2)
        expectEqual(model.partCount, 2)
        expectEqual(model.sizeBytes, UInt64(first.count + second.count), "the size is both parts together")
        expectEqual(model.info?.fileBytes, UInt64(first.count + second.count), "and that is the size the load is planned with")
        expectEqual(model.quantisation, "Q4_K_M")
        expectEqual(library.scan().map { $0.id }, [model.id])

        let listed = HFModelFile(name: "Qwen4-35B-A3B-UD-Q4_K_M.gguf", quantisation: "Q4_K_M", parts: [
            HFFile(path: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00001-of-00002.gguf", size: UInt64(first.count)),
            HFFile(path: "UD-Q4_K_M/Qwen4-35B-A3B-UD-Q4_K_M-00002-of-00002.gguf", size: UInt64(second.count))], folder: "UD-Q4_K_M")
        expectEqual(library.location(of: listed, repo: "unsloth/Qwen4-35B-A3B-GGUF")?.count, 2)
        var wrongSize = listed
        wrongSize.parts[1].size += 1
        expect(library.location(of: wrongSize, repo: "unsloth/Qwen4-35B-A3B-GGUF") == nil, "a part of the wrong size does not count as downloaded")
    }

    test("Library: a split model with a part missing is shown as incomplete and cannot be loaded")
    {
        let root = temporaryFolder("part-missing")
        let library = ModelLibrary(folder: root)
        let repo = root.appendingPathComponent("pub/big-GGUF")
        try FakeModel.write(FakeModel.gguf(values: 2000), to: repo.appendingPathComponent("big-Q4_K_M-00001-of-00003.gguf"))
        try FakeModel.write(FakeModel.gguf(values: 2000), to: repo.appendingPathComponent("big-Q4_K_M-00003-of-00003.gguf"))
        try Data(count: 512).write(to: repo.appendingPathComponent("big-Q4_K_M-00002-of-00003.gguf.part"))
        try FakeModel.write(FakeModel.gguf(values: 100), to: repo.appendingPathComponent("tail-Q8_0-00002-of-00002.gguf"))

        expect(library.scan().isEmpty, "nothing here can be loaded")
        let all = library.scanAll()
        expectEqual(all.map { $0.fileName }, ["big-Q4_K_M-00001-of-00003.gguf", "tail-Q8_0-00001-of-00002.gguf"])
        expectEqual(all[0].status, .incomplete("Part 2 of 3 is missing."))
        expectEqual(all[0].parts.count, 2)
        expectEqual(all[1].status, .incomplete("Part 1 of 2 is missing."))

        try FileManager.default.moveItem(at: repo.appendingPathComponent("big-Q4_K_M-00002-of-00003.gguf.part"),
                                         to: repo.appendingPathComponent("big-Q4_K_M-00002-of-00003.gguf"))
        expectEqual(library.scan().map { $0.fileName }, ["big-Q4_K_M-00001-of-00003.gguf"])
    }

    test("Library: a file cut short part-way through a download is not offered for loading")
    {
        let root = temporaryFolder("cut-short")
        let library = ModelLibrary(folder: root)
        let whole = FakeModel.gguf(values: 5000)
        try whole.write(to: root.appendingPathComponent("probe.gguf"))
        let check = try ModelFileCheck.inspect(url: root.appendingPathComponent("probe.gguf"), fileBytes: UInt64(whole.count))
        expectEqual(check.neededBytes, UInt64(whole.count), "the header says exactly how long the file must be")
        expectEqual(check.tensorCount, 1)
        try FileManager.default.removeItem(at: root.appendingPathComponent("probe.gguf"))

        //Left behind when another tool is interrupted
        try FakeModel.write(whole.prefix(whole.count / 2), to: root.appendingPathComponent("pub/half/half-Q4_K_M.gguf"))
        try FakeModel.write(whole, to: root.appendingPathComponent("pub/whole/whole-Q4_K_M.gguf"))
        try FakeModel.write(whole, to: root.appendingPathComponent("pub/split/s-Q4_K_M-00001-of-00002.gguf"))
        try FakeModel.write(whole.prefix(whole.count - 100), to: root.appendingPathComponent("pub/split/s-Q4_K_M-00002-of-00002.gguf"))
        //Reserved at full size by another tool but still filling in
        try FakeModel.write(whole, to: root.appendingPathComponent("pub/aria/a-Q4_K_M.gguf"))
        try Data("x".utf8).write(to: root.appendingPathComponent("pub/aria/a-Q4_K_M.gguf.aria2"))

        expectEqual(library.scan().map { $0.fileName }, ["whole-Q4_K_M.gguf"])
        let problems = Dictionary(uniqueKeysWithValues: library.scanAll().filter { !$0.isReady }.map { ($0.fileName, $0.status) })
        expectEqual(problems.count, 3)
        if case .incomplete(let reason)? = problems["half-Q4_K_M.gguf"] { expect(reason.contains("half-downloaded"), reason) } else { expect(false, "the half file") }
        if case .incomplete(let reason)? = problems["s-Q4_K_M-00001-of-00002.gguf"] { expect(reason.contains("part 2"), reason) } else { expect(false, "the split set") }
        expectEqual(problems["a-Q4_K_M.gguf"], .incomplete("Another download tool is still fetching it."))
    }

    test("Library: one damaged or fake file never stops the rest being listed")
    {
        let root = temporaryFolder("damaged")
        let library = ModelLibrary(folder: root)
        try FakeModel.write(FakeModel.gguf(values: 500), to: root.appendingPathComponent("pub/good/good-Q4_K_M.gguf"))
        try FakeModel.write(Data("this is not a model".utf8), to: root.appendingPathComponent("pub/bad/fake.gguf"))
        try FakeModel.write(Data(), to: root.appendingPathComponent("pub/bad/empty.gguf"))
        try FakeModel.write(Data("GGUF".utf8), to: root.appendingPathComponent("pub/bad/stub.gguf"))

        func le<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func text(_ value: String) -> Data { le(UInt64(value.utf8.count)) + Data(value.utf8) }
        let start = Data("GGUF".utf8) + le(UInt32(3))
        //The count times the item size overflows
        let overflow = start + le(UInt64(0)) + le(UInt64(1)) + text("tokenizer.ggml.tokens") + le(UInt32(9)) + le(UInt32(10)) + le(UInt64.max / 2) + Data(count: 64)
        //Not-a-number as the layer count
        let notANumber = start + le(UInt64(0)) + le(UInt64(2)) + text("general.architecture") + le(UInt32(8)) + text("llama")
                       + text("llama.block_count") + le(UInt32(6)) + le(Float.nan.bitPattern) + Data(count: 64)
        //Counts far beyond what the file could hold
        let hugeCounts = start + le(UInt64.max) + le(UInt64.max) + Data(count: 64)
        //A string that runs past the end of the file
        let longString = start + le(UInt64(0)) + le(UInt64(1)) + text("general.name") + le(UInt32(8)) + le(UInt64(1) << 40) + Data(count: 64)
        //A shape that multiplies out past 64 bits
        let hugeTensor = start + le(UInt64(1)) + le(UInt64(0)) + text("w") + le(UInt32(2)) + le(UInt64.max) + le(UInt64.max) + le(UInt32(0)) + le(UInt64(0)) + Data(count: 64)
        for (name, data) in [("overflow", overflow), ("nan", notANumber), ("counts", hugeCounts), ("string", longString), ("tensor", hugeTensor)]
        {
            try FakeModel.write(data, to: root.appendingPathComponent("pub/bad/\(name).gguf"))
        }

        expectEqual(library.scan().map { $0.fileName }, ["good-Q4_K_M.gguf"], "the good model is still listed")
        let bad = library.scanAll().filter { !$0.isReady }
        expectEqual(bad.count, 8)
        for model in bad
        {
            if case .unreadable(let reason) = model.status { expect(!reason.isEmpty) }
            else { expect(false, "\(model.fileName) should be unreadable, not \(model.status)") }
            expect(model.info == nil)
        }
    }

    test("Library: a model linked in from elsewhere is measured as itself, and deleting it removes only the link")
    {
        let folder = temporaryFolder("linked")
        let root = folder.appendingPathComponent("models", isDirectory: true)
        let library = ModelLibrary(folder: root)
        let real = folder.appendingPathComponent("elsewhere/model-Q4_K_M.gguf")
        let data = FakeModel.gguf(values: 20_000)
        try FakeModel.write(data, to: real)
        let link = root.appendingPathComponent("local/linked/model-Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

        let models = library.scan()
        expectEqual(models.count, 1)
        expectEqual(models.first?.sizeBytes, UInt64(data.count), "the size of the file, not of the link")
        expectEqual(models.first?.info?.fileBytes, UInt64(data.count))

        //The link's file is gone, like when its disk is unplugged
        let dangling = root.appendingPathComponent("local/gone/gone-Q8_0.gguf")
        try FileManager.default.createDirectory(at: dangling.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: folder.appendingPathComponent("unplugged/gone-Q8_0.gguf"))
        let gone = library.scanAll().first { $0.fileName == "gone-Q8_0.gguf" }
        if case .incomplete(let reason)? = gone?.status { expect(reason.contains("link"), reason) } else { expect(false, "the dangling link: \(String(describing: gone?.status))") }

        if let model = models.first { try library.delete(model) }
        expect((try? FileManager.default.attributesOfItem(atPath: link.path)) == nil, "the link is gone")
        expectEqual(try Data(contentsOf: real), data, "the file it pointed at is untouched")
    }

    test("Library: quantisation and size are read from the file, not trusted from its name")
    {
        let root = temporaryFolder("quant")
        let library = ModelLibrary(folder: root)
        try FakeModel.write(FakeModel.gguf(values: 100, fileType: 15), to: root.appendingPathComponent("imported/a/model.gguf")) //No label in the name
        try FakeModel.write(FakeModel.gguf(values: 100, fileType: 15), to: root.appendingPathComponent("imported/b/renamed-Q8_0.gguf")) //The label is wrong
        try FakeModel.write(FakeModel.gguf(values: 100, fileType: 15), to: root.appendingPathComponent("imported/c/tuned-UD-Q4_K_XL.gguf")) //A finer name for the same type
        try FakeModel.write(FakeModel.gguf(values: 100, fileType: 30), to: root.appendingPathComponent("imported/d/small-IQ4_XS.gguf"))
        try FakeModel.write(FakeModel.gguf(values: 100), to: root.appendingPathComponent("imported/e/old-Q5_K_M.gguf")) //Nothing in the header
        try FakeModel.write(FakeModel.gguf(values: 100, fileType: 1), to: root.appendingPathComponent("imported/f/full-f16.gguf"))
        let found = Dictionary(uniqueKeysWithValues: library.scan().map { ($0.fileName, $0.quantisation) })
        expectEqual(found["model.gguf"], "Q4_K_M")
        expectEqual(found["renamed-Q8_0.gguf"], "Q4_K_M", "the header wins over a name that disagrees")
        expectEqual(found["tuned-UD-Q4_K_XL.gguf"], "Q4_K_XL")
        expectEqual(found["small-IQ4_XS.gguf"], "IQ4_XS")
        expectEqual(found["old-Q5_K_M.gguf"], "Q5_K_M")
        expectEqual(found["full-f16.gguf"], "F16")
        expectEqual(HuggingFace.quantisation(fileType: 18), "Q6_K")
        expectEqual(HuggingFace.quantisation(fileType: 999), "")
        expectEqual(HuggingFace.quantisation(fileType: nil), "")
    }

    test("Library: delete goes to the Bin, takes every part, and tidies the empty folder")
    {
        let folder = temporaryFolder("bin")
        let root = folder.appendingPathComponent("models", isDirectory: true)
        let bin = folder.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let library = ModelLibrary(folder: root)
        var binned: [String] = []
        library.moveToBin =
        { file in
            binned.append(file.lastPathComponent)
            try FileManager.default.moveItem(at: file, to: bin.appendingPathComponent(file.lastPathComponent))
        }
        let repo = root.appendingPathComponent("pub/big-GGUF/Q4")
        for part in 1...3 { try FakeModel.write(FakeModel.gguf(values: 200, seed: part), to: repo.appendingPathComponent(String(format: "big-Q4_K_M-%05d-of-00003.gguf", part))) }
        try FakeModel.write(FakeModel.gguf(values: 200), to: root.appendingPathComponent("pub/other/keep-Q4_K_M.gguf"))

        guard let model = library.scan().first(where: { $0.partCount == 3 }) else
        {
            expect(false, "the split model is listed")
            return
        }
        expectEqual(library.filesToDelete(for: model).count, 3)
        try library.delete(model, toBin: true)
        expectEqual(binned.sorted(), ["big-Q4_K_M-00001-of-00003.gguf", "big-Q4_K_M-00002-of-00003.gguf", "big-Q4_K_M-00003-of-00003.gguf"])
        expectEqual(filesUnder(bin).count, 3, "the files are in the Bin, not destroyed")
        expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("pub/big-GGUF").path), "the emptied folders are tidied away")
        expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("pub/other/keep-Q4_K_M.gguf").path), "the other model is untouched")
        expect(FileManager.default.fileExists(atPath: root.path), "the models folder itself stays")
        expectEqual(library.scan().map { $0.fileName }, ["keep-Q4_K_M.gguf"])

        try FakeModel.write(FakeModel.gguf(values: 200), to: root.appendingPathComponent("pub/half/h-Q8_0-00001-of-00002.gguf"))
        try Data(count: 300).write(to: root.appendingPathComponent("pub/half/h-Q8_0-00002-of-00002.gguf.part"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("pub/half/h-Q8_0-00002-of-00002.gguf.part.json"))
        guard let half = library.scanAll().first(where: { !$0.isReady }) else
        {
            expect(false, "the incomplete model is listed")
            return
        }
        try library.delete(half, toBin: true)
        expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("pub/half").path), "nothing of it is left behind")

        //Some disks have no Bin, so nothing is removed and the error is passed on
        library.moveToBin = { _ in throw CocoaError(.featureUnsupported) }
        guard let keep = library.scan().first else { return }
        do
        {
            try library.delete(keep, toBin: true)
            expect(false, "the failure should be reported")
        }
        catch
        {
        }
        expect(FileManager.default.fileExists(atPath: keep.url.path), "the model is still there")
    }

    test("Library: import copies or moves, keeps a split model together and refuses what is not a whole model")
    {
        let folder = temporaryFolder("import")
        let library = ModelLibrary(folder: folder.appendingPathComponent("models", isDirectory: true))
        let outside = folder.appendingPathComponent("downloads", isDirectory: true)
        let single = FakeModel.gguf(values: 800, fileType: 15)
        try FakeModel.write(single, to: outside.appendingPathComponent("tiny-Q4_K_M.gguf"))
        let parts = (1...3).map { FakeModel.gguf(values: 300 * $0, fileType: 17, seed: $0) }
        for (index, data) in parts.enumerated() { try FakeModel.write(data, to: outside.appendingPathComponent(String(format: "big-Q5_K_M-%05d-of-00003.gguf", index + 1))) }

        let copied = try library.importFile(outside.appendingPathComponent("tiny-Q4_K_M.gguf"), mode: .copy)
        expectEqual(copied.path, library.folder.path + "/imported/tiny-Q4_K_M/tiny-Q4_K_M.gguf")
        expectEqual(try Data(contentsOf: copied), single)
        expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("tiny-Q4_K_M.gguf").path), "the original is still there after a copy")

        let moved = try library.importFile(outside.appendingPathComponent("big-Q5_K_M-00002-of-00003.gguf"), mode: .move)
        expectEqual(moved.lastPathComponent, "big-Q5_K_M-00001-of-00003.gguf")
        for (index, data) in parts.enumerated()
        {
            let name = String(format: "big-Q5_K_M-%05d-of-00003.gguf", index + 1)
            expectEqual(try Data(contentsOf: library.folder.appendingPathComponent("imported/big-Q5_K_M/\(name)")), data)
            expect(!FileManager.default.fileExists(atPath: outside.appendingPathComponent(name).path), "\(name) was moved, not copied")
        }
        let models = library.scan()
        expectEqual(models.map { $0.id }, ["imported/big-Q5_K_M/big-Q5_K_M-00001-of-00003.gguf", "imported/tiny-Q4_K_M/tiny-Q4_K_M.gguf"])
        expectEqual(models[0].sizeBytes, UInt64(parts.reduce(0) { $0 + $1.count }))
        expectEqual(models[0].quantisation, "Q5_K_M")

        do { try library.importFile(copied); expect(false, "importing the library's own file should be refused") }
        catch { expectEqual(error as? LibraryError, .alreadyInLibrary) }
        expectEqual(try Data(contentsOf: copied), single, "and it is still there, untouched")
        //The same file twice must not overwrite the first
        do { try library.importFile(outside.appendingPathComponent("tiny-Q4_K_M.gguf")); expect(false, "a second import should be refused") }
        catch { expectEqual(error as? LibraryError, .alreadyImported) }

        try FakeModel.write(parts[0], to: outside.appendingPathComponent("gap-Q4_K_M-00001-of-00002.gguf"))
        do { try library.importFile(outside.appendingPathComponent("gap-Q4_K_M-00001-of-00002.gguf")); expect(false, "a set with a part missing should be refused") }
        catch
        {
            if case .missingParts(let reason)? = error as? LibraryError { expect(reason.contains("part 2"), reason) } else { expect(false, "\(error)") }
        }
        expect(!FileManager.default.fileExists(atPath: library.folder.appendingPathComponent("imported/gap-Q4_K_M").path))

        try Data("nope".utf8).write(to: outside.appendingPathComponent("fake.gguf"))
        try single.prefix(single.count / 2).write(to: outside.appendingPathComponent("half-Q4_K_M.gguf"))
        for name in ["fake.gguf", "half-Q4_K_M.gguf"]
        {
            do { try library.importFile(outside.appendingPathComponent(name)); expect(false, "\(name) should be refused") }
            catch { if case .notAModel? = error as? LibraryError {} else { expect(false, "\(name): \(error)") } }
            expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent(name).path), "a refused file is left where it was")
        }

        //Imports the model itself, not the link to it
        try FakeModel.write(single, to: outside.appendingPathComponent("real/linked-Q4_K_M.gguf"))
        let link = outside.appendingPathComponent("shortcut-Q4_K_M.gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent("real/linked-Q4_K_M.gguf"))
        let viaLink = try library.importFile(link)
        let kind = try FileManager.default.attributesOfItem(atPath: viaLink.path)[.type] as? FileAttributeType
        expectEqual(kind, .typeRegular)
        expectEqual(try Data(contentsOf: viaLink), single)

        library.freeSpace = { _ in 10 }
        try FakeModel.write(single, to: outside.appendingPathComponent("roomy-Q4_K_M.gguf"))
        _ = try? library.importFile(outside.appendingPathComponent("roomy-Q4_K_M.gguf")) //Same disk, so the copy shares storage and needs no room
        expect(FileManager.default.fileExists(atPath: library.folder.appendingPathComponent("imported/roomy-Q4_K_M/roomy-Q4_K_M.gguf").path))
    }
}

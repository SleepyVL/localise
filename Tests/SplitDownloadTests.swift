import Foundation

private let QUICK: [Double] = [0.05, 0.05, 0.05, 0.05, 0.05] //Short retry waits, in seconds
private let TRI = "pub/tri-GGUF"
private let ONE = "pub/one-GGUF"
private let SLOWLY: [String: Any] = ["slow": 0.02, "chunk": 8192]

private func triParts() -> [Data]
{
    [FakeModel.gguf(values: 65_000, fileType: 15, seed: 1), FakeModel.gguf(values: 50_000, fileType: 15, seed: 2), FakeModel.gguf(values: 35_000, fileType: 15, seed: 3)]
}

private func triName(_ part: Int) -> String
{
    String(format: "tri-Q4_K_M-%05d-of-00003.gguf", part)
}

private func listed(_ hub: StubHub, _ repo: String) async throws -> HFModelFile
{
    let files = try await HuggingFace.listFiles(repo: repo, host: hub.host)
    guard let file = HuggingFace.modelFiles(from: files).first else { throw CocoaError(.fileNoSuchFile) }
    return file
}

private func size(_ url: URL) -> Int64?
{
    ModelPaths.fileSize(url).map { Int64($0) }
}

private func isFailed(_ state: DownloadState) -> Bool
{
    if case .failed = state { return true }
    return false
}

private func reason(_ state: DownloadState) -> String
{
    if case .failed(let reason) = state { return reason }
    return "not failed: \(state)"
}

func runChecksumTests()
{
    test("Checksum: the running sum matches known answers and survives being saved part-way")
    {
        var sum = RunningSHA256()
        sum.update(Data("abc".utf8))
        expectEqual(sum.hex(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        expectEqual(RunningSHA256().hex(), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")

        var bytes = Data(capacity: 300_000)
        for index in 0..<300_000 { bytes.append(UInt8(truncatingIfNeeded: index &* 7 &+ index / 13)) }
        var whole = RunningSHA256()
        whole.update(bytes)

        //Stops part-way through a block, saves, and carries on in a new sum
        var first = RunningSHA256()
        first.update(bytes.prefix(123_457))
        let saved = try JSONDecoder().decode(RunningSHA256.Saved.self, from: JSONEncoder().encode(first.saved))
        expectEqual(saved.byteCount, 123_457)
        guard var second = RunningSHA256(saved) else
        {
            expect(false, "the saved sum was refused")
            return
        }
        second.update(bytes.suffix(from: 123_457))
        expectEqual(second.hex(), whole.hex())
        expectEqual(second.byteCount, 300_000)

        //A damaged saved sum is refused, never used
        var damaged = saved
        damaged.state[10] ^= 1
        expect(RunningSHA256(damaged) == nil, "a changed state is refused")
        damaged = saved
        damaged.byteCount += 1
        expect(RunningSHA256(damaged) == nil, "a changed length is refused")
        damaged = saved
        damaged.state = Data(count: 5)
        expect(RunningSHA256(damaged) == nil, "a state of the wrong length is refused")

        let file = temporaryFolder("sum").appendingPathComponent("bytes.bin")
        try bytes.write(to: file)
        expectEqual(try RunningSHA256.ofFile(file), whole.hex())
        var third = first
        let reachedEnd = try third.update(fromFile: file, from: 123_457, to: 300_000)
        expect(reachedEnd)
        expectEqual(third.hex(), whole.hex())
        let stopped = try RunningSHA256.ofFile(file, shouldStop: { true })
        expect(stopped == nil, "it stops when asked")
    }

    test("Disk space: a download that will not fit is refused in plain words")
    {
        let folder = temporaryFolder("space")
        expect(DiskSpace.available(at: folder.appendingPathComponent("not/made/yet")) ?? 0 > 0, "a folder that does not exist yet is measured by the disk it will be on")
        expect(DiskSpace.shortfall(needed: 1_000_000, at: folder, free: { _ in 10_000_000_000 }) == nil)
        let short = DiskSpace.shortfall(needed: 35_000_000_000, at: folder, free: { _ in 20_000_000_000 })
        expectEqual(short, "Not enough disk space: this needs 35.0 GB more and the disk has 20.0 GB free.")
        expect(DiskSpace.shortfall(needed: 1_000_000, at: folder, free: { _ in 1_000_000 }) != nil, "exactly enough is not enough: some room is kept back")
        let tight = DiskSpace.shortfall(needed: 6_000_000, at: folder, free: { _ in 100_000_000 }) ?? ""
        expect(tight.contains("only") && tight.contains("clear"), "when it would fit but fill the disk, the message says why it is refused: \(tight)")
        expect(DiskSpace.shortfall(needed: 0, at: folder, free: { _ in 0 }) == nil, "nothing left to fetch needs no room")
    }
}

func runSplitDownloadTests() async
{
    guard let hub = StubHub("split-hub") else
    {
        test("Split download: the stub starts") { expect(false, "the stub file server did not start") }
        return
    }
    defer { hub.stop() }
    let parts = triParts()
    let total = Int64(parts.reduce(0) { $0 + $1.count })
    for (index, data) in parts.enumerated() { hub.add(TRI, "Q4_K_M/" + triName(index + 1), data) }
    hub.add(TRI, "README.md", Data("a model".utf8))
    let one = FakeModel.gguf(values: 75_000, fileType: 15, seed: 9)
    hub.add(ONE, "one-Q4_K_M.gguf", one)

    //Every part must match the server exactly, with nothing left over
    func expectWhole(_ library: ModelLibrary, line: Int = #line)
    {
        let folder = library.folder.appendingPathComponent(TRI + "/Q4_K_M")
        for (index, data) in parts.enumerated()
        {
            expect((try? Data(contentsOf: folder.appendingPathComponent(triName(index + 1)))) == data, "part \(index + 1) matches byte for byte", line: line)
        }
        expectEqual(filesUnder(library.folder), (1...3).map { TRI + "/Q4_K_M/" + triName($0) }, "only the three parts are left: no partial files, no notes", line: line)
        let models = library.scan()
        expectEqual(models.count, 1, "one model in the library", line: line)
        expectEqual(models.first?.parts.count, 3, line: line)
        expectEqual(models.first?.sizeBytes, UInt64(total), line: line)
        expectEqual(models.first?.url.lastPathComponent, triName(1), line: line)
    }

    await asyncTest("Split download: three parts arrive as one download and become one model")
    {
        hub.setFaults([:])
        let library = ModelLibrary(folder: temporaryFolder("tri-whole"))
        let file = try await listed(hub, TRI)
        expectEqual(file.parts.count, 3)
        expectEqual(file.size, UInt64(total))
        expectEqual(file.id, "Q4_K_M/tri-Q4_K_M.gguf")
        expect(file.parts.allSatisfy { $0.sha256?.count == 64 }, "the listing carries a SHA-256 sum for every part")
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else
        {
            expect(false, "the download could not be set up")
            return
        }
        expectEqual(set.state, .waiting)
        expectEqual(set.totalBytes, total, "the total is every part together before a byte has arrived")
        expectEqual(set.receivedBytes, 0)
        var highest: Int64 = 0
        var wentBackwards = false
        set.start()
        let done = await waitUntil(20)
        {
            let now = set.receivedBytes
            if now < highest { wentBackwards = true }
            highest = max(highest, now)
            return set.state == .finished || isFailed(set.state)
        }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expect(!wentBackwards, "the combined progress never goes backwards between parts")
        expectEqual(set.receivedBytes, total)
        expectEqual(set.fraction, 1)
        expectWhole(library)
        expectEqual(hub.requests(containing: "tri-Q4_K_M").count, 3, "each part was asked for once")
        expect(DownloadSet.restore(in: library.folder).isEmpty, "nothing is left to restore")
        expectEqual(library.location(of: file, repo: TRI)?.count, 3, "Discover sees it as downloaded")

        let again = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK)
        expectEqual(again?.state, .finished)
        expectEqual(hub.requests(containing: "tri-Q4_K_M").count, 3)
    }

    await asyncTest("Split download: pause and resume across the join between two parts")
    {
        hub.setFaults(SLOWLY)
        let before = hub.requests().count
        let library = ModelLibrary(folder: temporaryFolder("tri-pause"))
        let file = try await listed(hub, TRI)
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        let folder = set.folder
        set.start()
        let inSecond = await waitUntil(20) { set.currentPart == 2 && set.jobs[1].receivedBytes > 40_000 }
        expect(inSecond, "the second part is under way")
        expect(set.bytesPerSecond >= 0)
        set.pause()
        expectEqual(set.state, .paused, "paused at once")
        await set.settle()

        let kept = size(folder.appendingPathComponent(triName(2) + ".part")) ?? -1
        expectEqual((try? Data(contentsOf: folder.appendingPathComponent(triName(1)))), parts[0], "the first part is finished and has its real name")
        expect(kept > 0 && kept < Int64(parts[1].count), "the second part is partly there: \(kept) bytes")
        expect(size(folder.appendingPathComponent(triName(2))) == nil, "and does not have its real name yet")
        expect(size(folder.appendingPathComponent(triName(3))) == nil && size(folder.appendingPathComponent(triName(3) + ".part")) == nil, "the third part has not begun")
        expectEqual(set.receivedBytes, Int64(parts[0].count) + kept, "the figure shown is both parts' bytes together")
        expectEqual(set.totalBytes, total)
        expect(library.scan().isEmpty, "a model with parts still to come is not offered for loading")
        expectEqual(library.scanAll().map { $0.status }, [.downloading], "the library knows it is a download in progress, not a broken model")
        try await Task.sleep(nanoseconds: 150_000_000)
        expectEqual(set.receivedBytes, Int64(parts[0].count) + kept, "nothing more arrives while paused")

        set.start()
        let done = await waitUntil(30) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectWhole(library)
        let seen = Array(hub.requests().dropFirst(before))
        expectEqual(seen.filter { $0.contains(triName(1)) }.count, 1, "the finished part was not fetched again: \(seen)")
        expectEqual(seen.filter { $0.contains(triName(2)) }.count, 2)
        expect(seen.contains { $0.contains(triName(2)) && $0.contains("range=bytes=\(kept)- ") && $0.hasSuffix("-> 206") }, "the resume asked for the rest of part 2 only: \(seen)")
        expectEqual(seen.filter { $0.contains(triName(3)) }.count, 1)
    }

    await asyncTest("Split download: quitting part-way restores one paused row, which finishes the whole model")
    {
        hub.setFaults(SLOWLY)
        let root = temporaryFolder("tri-quit")
        let file = try await listed(hub, TRI)
        var kept: Int64 = 0
        do
        {
            let library = ModelLibrary(folder: root)
            guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
            set.start()
            _ = await waitUntil(20) { set.currentPart == 2 && set.jobs[1].receivedBytes > 60_000 }
            set.pause()
            await set.settle()
            let partial = set.folder.appendingPathComponent(triName(2) + ".part")
            kept = size(partial) ?? -1

            //Puts the notes back to how a kill part-way would have left them
            let notes = partial.appendingPathExtension("json")
            var info = try JSONDecoder().decode(PartialInfo.self, from: Data(contentsOf: notes))
            expectEqual(info.sum?.byteCount, kept, "a pause saves the sum up to the last byte")
            var earlier = RunningSHA256()
            _ = try earlier.update(fromFile: partial, from: 0, to: 24_000)
            info.sum = earlier.saved
            try JSONEncoder().encode(info).write(to: notes)
        }
        hub.setFaults([:])
        let before = hub.requests().count

        //The next launch only has what is on disk
        let library = ModelLibrary(folder: root)
        let restored = DownloadSet.restore(in: root, retryDelays: QUICK)
        expectEqual(restored.count, 1, "one row for the whole model, not one for each part")
        guard let set = restored.first else { return }
        expectEqual(set.manifest.repo, TRI)
        expectEqual(set.manifest.fileID, file.id, "it is the same download Discover would start, so pressing Download joins it")
        expectEqual(set.manifest.name, "tri-Q4_K_M.gguf")
        expectEqual(set.state, .paused)
        expectEqual(set.jobs.map { $0.state }, [.finished, .paused, .waiting])
        expectEqual(set.receivedBytes, Int64(parts[0].count) + kept)
        expectEqual(set.totalBytes, total)
        expectEqual(set.currentPart, 2)

        let pressed = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK)
        expectEqual(pressed?.jobs.map { $0.state }, [.finished, .paused, .waiting])
        expectEqual(pressed?.manifest, set.manifest)

        set.start()
        let done = await waitUntil(30) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectWhole(library)
        let seen = Array(hub.requests().dropFirst(before))
        expect(!seen.contains { $0.contains(triName(1)) }, "the part finished before the quit was not asked for again: \(seen)")
        expect(seen.contains { $0.contains(triName(2)) && $0.contains("range=bytes=\(kept)- ") }, "part 2 carried on from where it was: \(seen)")
        expect(DownloadSet.restore(in: root).isEmpty)
    }

    await asyncTest("Split download: quitting exactly between two parts restores one row too")
    {
        hub.setFaults([:])
        let root = temporaryFolder("tri-between")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, TRI)
        guard let template = library.downloadSet(repo: TRI, file: file, host: hub.host) else { return }
        try FakeModel.write(parts[0], to: template.folder.appendingPathComponent(triName(1)))
        try JSONEncoder().encode(template.manifest).write(to: template.noteURL)
        let before = hub.requests().count

        expect(library.scan().isEmpty, "one part of three is not a model")
        let restored = DownloadSet.restore(in: root, retryDelays: QUICK)
        expectEqual(restored.count, 1)
        guard let set = restored.first else { return }
        expectEqual(set.state, .paused)
        expectEqual(set.jobs.map { $0.state }, [.finished, .waiting, .waiting])
        expectEqual(set.receivedBytes, Int64(parts[0].count))
        expectEqual(set.totalBytes, total)
        set.start()
        let done = await waitUntil(20) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectWhole(library)
        let seen = Array(hub.requests().dropFirst(before))
        expectEqual(seen.count, 2, "only the two missing parts were fetched: \(seen)")
    }

    await asyncTest("Split download: a partial file from before these notes existed still comes back")
    {
        hub.setFaults([:])
        let root = temporaryFolder("old-partial")
        let destination = root.appendingPathComponent(ONE + "/one-Q4_K_M.gguf")
        try FakeModel.write(one.prefix(50_000), to: destination.appendingPathExtension("part"))
        let address = HuggingFace.downloadURL(repo: ONE, path: "one-Q4_K_M.gguf", host: hub.host).absoluteString
        try JSONEncoder().encode(PartialInfo(url: address, etag: nil, total: Int64(one.count))).write(to: destination.appendingPathExtension("part.json"))
        //A stray note with no partial file is not a download
        try Data("{}".utf8).write(to: root.appendingPathComponent(ONE + "/ghost.gguf.part.json"))

        let restored = DownloadSet.restore(in: root, retryDelays: QUICK)
        expectEqual(restored.count, 1)
        guard let set = restored.first else { return }
        expectEqual(set.manifest.repo, ONE)
        expectEqual(set.state, .paused)
        expectEqual(set.receivedBytes, 50_000)
        set.start()
        let done = await waitUntil(20) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectEqual(try Data(contentsOf: destination), one)
    }

    await asyncTest("Split download: cancel removes every part, finished or not")
    {
        hub.setFaults(SLOWLY)
        let root = temporaryFolder("tri-cancel")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, TRI)
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        _ = await waitUntil(20) { set.currentPart == 2 && set.jobs[1].receivedBytes > 30_000 }
        expect(size(set.folder.appendingPathComponent(triName(1))) != nil, "a finished part is on disk before the cancel")
        set.cancel()
        expectEqual(set.state, .cancelled)
        await set.settle()
        expectEqual(filesUnder(root), [], "nothing of the model is left")
        expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("pub").path), "and its empty folders are tidied away")
        expect(FileManager.default.fileExists(atPath: root.path), "the models folder itself stays")
        expect(DownloadSet.restore(in: root).isEmpty)
        expect(library.scanAll().isEmpty)
        try await Task.sleep(nanoseconds: 150_000_000)
        expectEqual(filesUnder(root), [], "and nothing comes back")

        guard let second = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        second.start()
        _ = await waitUntil(20) { second.currentPart == 2 && second.jobs[1].receivedBytes > 10_000 }
        second.pause()
        await second.settle()
        expect(!filesUnder(root).isEmpty)
        second.cancel()
        await second.settle()
        expectEqual(filesUnder(root), [])
    }

    await asyncTest("Split download: a part that fails its check does not leave the model looking complete")
    {
        hub.setFaults(["corrupt": triName(3)])
        let root = temporaryFolder("tri-bad-part")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, TRI)
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        let ended = await waitUntil(20) { set.state == .finished || isFailed(set.state) }
        expect(ended && isFailed(set.state), "it failed: \(set.state)")
        expect(reason(set.state).contains("Part 3 of 3") && reason(set.state).contains("SHA-256"), reason(set.state))
        expect(size(set.folder.appendingPathComponent(triName(3))) == nil, "the bad part never gets its real name")
        expect(size(set.folder.appendingPathComponent(triName(3) + ".part")) == nil, "and the bad bytes are thrown away")
        expect(size(set.folder.appendingPathComponent(triName(1))) != nil && size(set.folder.appendingPathComponent(triName(2))) != nil, "the good parts are kept")
        expect(library.scan().isEmpty, "the model is not offered for loading")
        expectEqual(library.location(of: file, repo: TRI) == nil, true, "and Discover does not call it downloaded")
        expectEqual(set.receivedBytes, Int64(parts[0].count + parts[1].count))

        hub.setFaults([:])
        let restored = DownloadSet.restore(in: root, retryDelays: QUICK)
        expectEqual(restored.count, 1)
        expectEqual(restored.first?.jobs.map { $0.state }, [.finished, .finished, .waiting])
        set.start()
        let done = await waitUntil(20) { set.state == .finished }
        expect(done, "finished on the second go: \(set.state)")
        expectWhole(library)
    }

    await asyncTest("Split download: parts already fetched by hand are built on, not fetched again")
    {
        hub.setFaults([:])
        let root = temporaryFolder("tri-by-hand")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, TRI)
        //Two of the three parts are where a download by hand would put them
        try FakeModel.write(parts[0], to: root.appendingPathComponent(TRI + "/" + triName(1)))
        try FakeModel.write(parts[2], to: root.appendingPathComponent(TRI + "/" + triName(3)))
        let before = hub.requests().count
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        expectEqual(set.folder.path, root.appendingPathComponent(TRI).path, "the download goes where the parts already are")
        expectEqual(set.jobs.map { $0.state }, [.finished, .waiting, .finished])
        expectEqual(set.remainingBytes, Int64(parts[1].count))
        set.start()
        let done = await waitUntil(20) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        let seen = Array(hub.requests().dropFirst(before))
        expectEqual(seen.count, 1, "only the missing part was fetched: \(seen)")
        expectEqual(library.scan().first?.parts.count, 3)
        expectEqual(library.location(of: file, repo: TRI)?.count, 3)
    }

    await asyncTest("Integrity: a file of the wrong size or with the wrong sum is never given its real name")
    {
        hub.setFaults([:])
        let root = temporaryFolder("integrity")
        let library = ModelLibrary(folder: root)
        let honest = try await listed(hub, ONE)
        let destination = root.appendingPathComponent(ONE + "/one-Q4_K_M.gguf")

        var wrongSize = honest
        wrongSize.parts[0].size += 5
        guard let first = library.downloadSet(repo: ONE, file: wrongSize, host: hub.host, retryDelays: QUICK) else { return }
        first.start()
        _ = await waitUntil(20) { isFailed(first.state) || first.state == .finished }
        expect(reason(first.state).contains("listing"), reason(first.state))
        expect(size(destination) == nil && size(destination.appendingPathExtension("part")) == nil, "nothing is kept")

        //Right size but wrong contents, only the sum can tell
        var wrongSum = honest
        wrongSum.parts[0].sha256 = String(repeating: "0", count: 64)
        guard let second = library.downloadSet(repo: ONE, file: wrongSum, host: hub.host, retryDelays: QUICK) else { return }
        second.start()
        _ = await waitUntil(20) { isFailed(second.state) || second.state == .finished }
        expect(reason(second.state).contains("SHA-256"), reason(second.state))
        expect(size(destination) == nil && size(destination.appendingPathExtension("part")) == nil, "nothing is kept")
        expect(library.scanAll().allSatisfy { $0.status == .downloading } && library.scan().isEmpty)
        second.cancel()
        await second.settle()

        //Caught by the sum even when the listing gave no size
        hub.setFaults(["grow": "one-Q4_K_M"])
        var noSize = honest
        noSize.parts[0].size = 0
        guard let third = library.downloadSet(repo: ONE, file: noSize, host: hub.host, retryDelays: QUICK) else { return }
        third.start()
        _ = await waitUntil(20) { isFailed(third.state) || third.state == .finished }
        expect(isFailed(third.state), "the longer file was refused: \(third.state)")
        expect(size(destination) == nil)
        third.cancel()
        await third.settle()

        //Small files have no sum in the listing, so only the size is checked
        hub.setFaults([:])
        var noSum = honest
        noSum.parts[0].sha256 = nil
        guard let fourth = library.downloadSet(repo: ONE, file: noSum, host: hub.host, retryDelays: QUICK) else { return }
        fourth.start()
        _ = await waitUntil(20) { isFailed(fourth.state) || fourth.state == .finished }
        expectEqual(fourth.state, .finished)
        expectEqual(try Data(contentsOf: destination), one)
        expectEqual(filesUnder(root), [ONE + "/one-Q4_K_M.gguf"])
    }

    await asyncTest("Integrity: the sum is right after a resume, whatever state the saved sum was in")
    {
        let file = try await listed(hub, ONE)
        //No saved sum, a rubbish sum, and a tail spoiled after the sum was saved
        for trouble in ["none", "rubbish", "bytes"]
        {
            hub.setFaults(SLOWLY)
            let root = temporaryFolder("resume-sum-\(trouble)")
            let library = ModelLibrary(folder: root)
            guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
            set.start()
            _ = await waitUntil(20) { set.receivedBytes > 90_000 }
            set.pause()
            await set.settle()
            let partial = set.folder.appendingPathComponent("one-Q4_K_M.gguf.part")
            let notes = partial.appendingPathExtension("json")
            var info = try JSONDecoder().decode(PartialInfo.self, from: Data(contentsOf: notes))
            expect(info.sum != nil && info.sum?.byteCount == size(partial), "a pause saves the running sum")
            switch trouble
            {
            case "none":
                info.sum = nil
            case "rubbish":
                let length = info.sum?.state.count ?? 104
                info.sum?.state = Data(repeating: 0x5A, count: length)
            default:
                var earlier = RunningSHA256()
                _ = try earlier.update(fromFile: partial, from: 0, to: 16_000)
                info.sum = earlier.saved
                let handle = try FileHandle(forWritingTo: partial)
                try handle.seek(toOffset: 50_000)
                try handle.write(contentsOf: Data([0xDE, 0xAD, 0xBE, 0xEF]))
                try handle.close()
            }
            try JSONEncoder().encode(info).write(to: notes)
            hub.setFaults([:])

            guard let resumed = DownloadSet.restore(in: root, retryDelays: QUICK).first else
            {
                expect(false, "\(trouble): nothing was restored")
                continue
            }
            resumed.start()
            _ = await waitUntil(20) { resumed.state == .finished || isFailed(resumed.state) }
            if trouble == "bytes"
            {
                expect(reason(resumed.state).contains("damaged"), "the spoiled bytes are caught: \(resumed.state)")
                expect(size(set.folder.appendingPathComponent("one-Q4_K_M.gguf")) == nil, "and the file is not kept")
                expect(size(partial) == nil)
            }
            else
            {
                expectEqual(resumed.state, .finished, "\(trouble): the file is read back from disk and found sound")
                expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one)
            }
        }
    }

    await asyncTest("Integrity: a server that ignores Range requests starts the file again and still ends right")
    {
        var faults = SLOWLY
        faults["norange"] = true
        hub.setFaults(faults)
        let before = hub.requests().count
        let root = temporaryFolder("norange")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        _ = await waitUntil(20) { set.receivedBytes > 120_000 }
        set.pause()
        await set.settle()
        let kept = set.receivedBytes
        set.start()
        var said: String?
        var lowest = Int64.max
        let done = await waitUntil(30)
        {
            if let note = set.note { said = note }
            lowest = min(lowest, set.receivedBytes)
            return set.state == .finished || isFailed(set.state)
        }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one, "the file is exact, not the old bytes with the whole file after them")
        expect(lowest < kept, "the count went back to the start: \(lowest) from \(kept)")
        expect(said?.contains("from the start") == true, "and the row says why: \(said ?? "nothing")")
        let seen = Array(hub.requests().dropFirst(before))
        expect(seen.contains { $0.contains("range=bytes=\(kept)- ") && $0.hasSuffix("-> 200") }, "the resume was answered with the whole file: \(seen)")
    }

    await asyncTest("Integrity: a redirect to another host still resumes from the right byte")
    {
        var faults = SLOWLY
        faults["redirect"] = true
        hub.setFaults(faults)
        let before = hub.requests().count
        let root = temporaryFolder("redirect")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        _ = await waitUntil(20) { set.receivedBytes > 100_000 }
        set.pause()
        await set.settle()
        let kept = set.receivedBytes
        expect(kept > 0 && kept < Int64(one.count))
        //Keep the address asked for, not the one it was redirected to
        let info = try JSONDecoder().decode(PartialInfo.self, from: Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf.part.json")))
        expect(info.url.contains("/resolve/main/") && !info.url.contains("/cdn/"), info.url)
        set.start()
        let done = await waitUntil(30) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one)
        let seen = Array(hub.requests().dropFirst(before))
        expectEqual(seen.filter { $0.hasSuffix("-> 302") }.count, 2, "both requests were sent on: \(seen)")
        expect(seen.contains { $0.hasPrefix("GET cdn ") && $0.contains("range=bytes=\(kept)- if-range=\"") && $0.hasSuffix("-> 206") },
               "the second host was asked for the rest only, with the file's fingerprint: \(seen)")
    }

    await asyncTest("Integrity: a dropped line and a busy server part-way are retried, and the download finishes")
    {
        //Cut off after 100,000 bytes, then two 503s, then it works
        hub.setFaults(["slow": 0.01, "chunk": 8192, "drop_after": 100_000, "drop_times": 1, "status": 503, "status_from": 1, "status_times": 2, "retry_after": 0])
        let before = hub.requests().count
        let root = temporaryFolder("busy")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        var notes = Set<String>()
        let done = await waitUntil(30)
        {
            if let note = set.note { notes.insert(note) }
            return set.state == .finished || isFailed(set.state)
        }
        expect(done && set.state == .finished, "finished without anybody pressing resume: \(set.state)")
        expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one)
        let seen = Array(hub.requests().dropFirst(before))
        expectEqual(seen.filter { $0.hasSuffix("-> 503") }.count, 2, "\(seen)")
        //The last few bytes may be lost with the line, so allow a little under 100,000
        let resumedFrom = seen.last.flatMap { $0.components(separatedBy: "range=bytes=").last }.flatMap { Int($0.prefix { $0.isNumber }) } ?? 0
        expect(resumedFrom > 50_000 && resumedFrom <= 100_000 && seen.last?.hasSuffix("-> 206") == true, "it carried on from where the line dropped, not from the start: \(seen)")
        expectEqual(seen.count, 4, "one cut off, two refused, one that finished: \(seen)")
        expect(notes.contains { $0.contains("Trying again") }, "the row said it was waiting to try again: \(notes)")
    }

    await asyncTest("Integrity: a server that keeps refusing ends in a clear failure with the partial file kept")
    {
        //Cut off after 100,000 bytes, then always 429
        hub.setFaults(["slow": 0.01, "chunk": 8192, "drop_after": 100_000, "drop_times": 1, "status": 429, "status_from": 1])
        let root = temporaryFolder("limited")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: [0.02, 0.02]) else { return }
        set.start()
        _ = await waitUntil(30) { set.state == .finished || isFailed(set.state) }
        expect(reason(set.state).contains("limiting") && reason(set.state).contains("kept"), reason(set.state))
        let kept = size(set.folder.appendingPathComponent("one-Q4_K_M.gguf.part")) ?? -1
        expect(kept > 50_000 && kept <= 100_000, "what arrived is kept: \(kept) bytes")
        expectEqual(set.receivedBytes, kept)
        expect(library.scan().isEmpty)

        hub.setFaults(["status": 429, "retry_after": 600])
        set.start()
        _ = await waitUntil(20) { isFailed(set.state) }
        expect(reason(set.state).contains("about 10 minutes"), reason(set.state))
        expectEqual(size(set.folder.appendingPathComponent("one-Q4_K_M.gguf.part")), kept, "still kept")

        hub.setFaults(["status": 502])
        set.start()
        _ = await waitUntil(20) { isFailed(set.state) }
        expect(reason(set.state).contains("HTTP 502"), reason(set.state))

        hub.setFaults([:])
        let before = hub.requests().count
        set.start()
        let done = await waitUntil(20) { set.state == .finished }
        expect(done, "finished: \(set.state)")
        expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one)
        expect(hub.requests().dropFirst(before).first?.contains("range=bytes=\(kept)- ") == true, "\(hub.requests().dropFirst(before))")
    }

    await asyncTest("Integrity: a download that will not fit on the disk is refused before it begins")
    {
        hub.setFaults([:])
        let before = hub.requests().count
        let root = temporaryFolder("full")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, TRI)
        guard let set = library.downloadSet(repo: TRI, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.freeSpace = { _ in 300_000 } //Less than the model needs
        set.start()
        expect(reason(set.state).hasPrefix("Not enough disk space"), reason(set.state))
        await set.settle()
        expectEqual(filesUnder(root), [], "nothing was written")
        expectEqual(hub.requests().count, before, "and nothing was asked of the server")

        //Only what is still to come needs room
        set.freeSpace = { _ in total + DiskSpace.MARGIN + 1 }
        set.start()
        let done = await waitUntil(20) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
    }

    await asyncTest("Integrity: a gated repository's refusal is said plainly")
    {
        hub.setFaults(["gated": [ONE]])
        let root = temporaryFolder("gated")
        let library = ModelLibrary(folder: root)
        let info = try await HuggingFace.repoInfo(repo: ONE, host: hub.host)
        expect(info.gated, "the repository's details say it is gated")
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        _ = await waitUntil(20) { isFailed(set.state) || set.state == .finished }
        expect(reason(set.state).contains("account"), reason(set.state))
        set.cancel()
        await set.settle()
        expectEqual(filesUnder(root), [])
    }

    await asyncTest("Download: pausing and starting again at once never leaves two writers on one file")
    {
        hub.setFaults(["slow": 0.01, "chunk": 4096])
        let root = temporaryFolder("flicker")
        let library = ModelLibrary(folder: root)
        let file = try await listed(hub, ONE)
        guard let set = library.downloadSet(repo: ONE, file: file, host: hub.host, retryDelays: QUICK) else { return }
        set.start()
        for _ in 0..<8
        {
            try await Task.sleep(nanoseconds: 60_000_000)
            set.pause()
            set.start() //No wait, the new run must queue behind the old one
        }
        let done = await waitUntil(30) { set.state == .finished || isFailed(set.state) }
        expect(done && set.state == .finished, "finished: \(set.state)")
        expectEqual(try Data(contentsOf: set.folder.appendingPathComponent("one-Q4_K_M.gguf")), one)
    }
}

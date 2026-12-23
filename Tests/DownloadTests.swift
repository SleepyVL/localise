import Foundation

func runDownloadPlannerTests()
{
    test("Download: a fresh download sends no Range header")
    {
        let request = DownloadPlanner.request(url: URL(string: "http://x/y")!, existingBytes: 0, etag: nil)
        expect(request.value(forHTTPHeaderField: "Range") == nil)
    }

    test("Download: a resume asks for the missing bytes only if the file is unchanged")
    {
        let request = DownloadPlanner.request(url: URL(string: "http://x/y")!, existingBytes: 4096, etag: "\"abc\"")
        expectEqual(request.value(forHTTPHeaderField: "Range"), "bytes=4096-")
        expectEqual(request.value(forHTTPHeaderField: "If-Range"), "\"abc\"")
    }

    test("Download: the server's answer decides whether to append or start again")
    {
        expectEqual(DownloadPlanner.interpret(status: 206, contentLength: 900, contentRange: "bytes 100-999/1000", existingBytes: 100), .append(total: 1000))
        expectEqual(DownloadPlanner.interpret(status: 206, contentLength: 900, contentRange: nil, existingBytes: 100), .append(total: 1000))
        expectEqual(DownloadPlanner.interpret(status: 200, contentLength: 1000, contentRange: nil, existingBytes: 100), .restart(total: 1000))
        expectEqual(DownloadPlanner.interpret(status: 416, contentLength: 0, contentRange: "bytes */1000", existingBytes: 1000), .complete)
        //More on disk than the whole file, so it starts again
        expectEqual(DownloadPlanner.interpret(status: 416, contentLength: 0, contentRange: "bytes */1000", existingBytes: 5000), .startAgain)
        if case .failed(let reason) = DownloadPlanner.interpret(status: 401, contentLength: 0, contentRange: nil, existingBytes: 0)
        {
            expect(reason.contains("account"))
        }
        else { expect(false) }
        expectEqual(DownloadPlanner.totalFromContentRange("bytes 0-9/123456"), 123456)
    }
}

private func waitFor(_ seconds: Double, _ condition: () -> Bool) async -> Bool
{
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline
    {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

func runDownloadLiveTests() async
{
    let folder = temporaryFolder("download")
    let source = folder.appendingPathComponent("source.bin")
    let log = folder.appendingPathComponent("ranges.log")
    //Bytes that differ everywhere, so a bad join would show
    var bytes = Data(capacity: 600_000)
    for index in 0..<600_000 { bytes.append(UInt8(truncatingIfNeeded: index &* 31 &+ index / 251)) }
    try? bytes.write(to: source)

    guard let server = StubServer(script: "stub_file_server.py", arguments: [source.path, log.path]) else
    {
        test("Download: stub file server starts") { expect(false, "the stub file server did not start") }
        return
    }
    defer { server.stop() }

    await asyncTest("Download: pause part-way, resume with a Range request, end with the exact file")
    {
        let destination = folder.appendingPathComponent("models/out.bin")
        let job = DownloadJob(url: URL(string: "http://127.0.0.1:\(server.port)/slow/file.bin")!, destination: destination)
        job.start()
        let partWay = await waitFor(10) { job.receivedBytes > 100_000 }
        expect(partWay, "some bytes arrived")
        job.pause()
        expectEqual(job.state, .paused)
        try await Task.sleep(nanoseconds: 200_000_000)
        let kept = (try FileManager.default.attributesOfItem(atPath: job.partURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        expect(kept > 0 && kept < 600_000, "a partial file is kept: \(kept) bytes")
        expect(!FileManager.default.fileExists(atPath: destination.path), "the real name is not used until the file is whole")

        //A new job, as after reopening the app
        let resumed = DownloadJob(url: job.url, destination: destination)
        expectEqual(resumed.state, .paused)
        expectEqual(resumed.receivedBytes, kept)
        expectEqual(resumed.totalBytes, 600_000)
        resumed.start()
        let done = await waitFor(30) { resumed.state == .finished }
        expect(done, "finished: \(resumed.state)")
        expectEqual(try Data(contentsOf: destination), bytes, "the joined file matches the original byte for byte")
        expect(!FileManager.default.fileExists(atPath: resumed.partURL.path), "the partial file is gone")
        expect(!FileManager.default.fileExists(atPath: resumed.infoURL.path))

        let ranges = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        expect(ranges.contains("range=bytes=\(kept)- if-range=\"stub-etag-1\""), "the server saw the resume request: \(ranges)")
    }

    await asyncTest("Download: cancel throws away the partial file")
    {
        let destination = folder.appendingPathComponent("models/cancelled.bin")
        let job = DownloadJob(url: URL(string: "http://127.0.0.1:\(server.port)/slow/file.bin")!, destination: destination)
        job.start()
        _ = await waitFor(10) { job.receivedBytes > 50_000 }
        job.cancel()
        expectEqual(job.state, .cancelled)
        try await Task.sleep(nanoseconds: 200_000_000)
        expect(!FileManager.default.fileExists(atPath: job.partURL.path))
        expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    await asyncTest("Download: a partial file for a different address is not built on")
    {
        let destination = folder.appendingPathComponent("models/other.bin")
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: 5000).write(to: destination.appendingPathExtension("part"))
        let note = PartialInfo(url: "http://elsewhere/old.bin", etag: nil, total: 9999)
        try JSONEncoder().encode(note).write(to: destination.appendingPathExtension("part.json"))

        let job = DownloadJob(url: URL(string: "http://127.0.0.1:\(server.port)/fast/file.bin")!, destination: destination)
        job.start()
        let done = await waitFor(30) { job.state == .finished }
        expect(done, "finished: \(job.state)")
        expectEqual(try Data(contentsOf: destination), bytes)
    }

    await asyncTest("Download: a missing server reports a failure")
    {
        let job = DownloadJob(url: URL(string: "http://127.0.0.1:1/none.bin")!, destination: folder.appendingPathComponent("models/none.bin"))
        job.retryDelays = [0.05, 0.05] //Two quick retries, then it gives up
        job.start()
        let failed = await waitFor(15) { if case .failed = job.state { return true } else { return false } }
        expect(failed, "state: \(job.state)")
    }
}

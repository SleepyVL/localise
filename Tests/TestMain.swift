import Foundation

//A small test runner, as XCTest does not come with the Command Line Tools

enum TestRun
{
    static var passed = 0
    static var failed = 0
    static var failures: [String] = []
    static var testsFolder = "" //Where the Python stub servers live
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String = "", line: Int = #line, file: String = #fileID)
{
    if !condition()
    {
        TestRun.failures.append("\(file):\(line) \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", line: Int = #line, file: String = #fileID)
{
    if actual != expected
    {
        TestRun.failures.append("\(file):\(line) \(message)\n      got:      \(actual)\n      expected: \(expected)")
    }
}

private func report(_ name: String)
{
    if TestRun.failures.isEmpty
    {
        TestRun.passed += 1
        print("PASS  \(name)")
    }
    else
    {
        TestRun.failed += 1
        print("FAIL  \(name)")
        for failure in TestRun.failures { print("      \(failure)") }
    }
    TestRun.failures = []
}

func test(_ name: String, _ body: () throws -> Void)
{
    do { try body() }
    catch { TestRun.failures.append("threw \(error)") }
    report(name)
}

func asyncTest(_ name: String, _ body: () async throws -> Void) async
{
    do { try await body() }
    catch { TestRun.failures.append("threw \(error)") }
    report(name)
}

func temporaryFolder(_ label: String) -> URL
{
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("localise-tests-\(label)-\(UUID().uuidString.prefix(8))")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.realLocation //The temporary folder is reached through a link on macOS
}

//Starts a Python stub server and waits for it to print "READY <port>"
final class StubServer
{
    let process = Process()
    private(set) var port = 0

    init?(script: String, arguments: [String])
    {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [TestRun.testsFolder + "/" + script] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        var text = ""
        let deadline = Date().addingTimeInterval(10)
        while !text.contains("\n"), Date() < deadline
        {
            let data = output.fileHandleForReading.availableData
            if data.isEmpty { break }
            text += String(decoding: data, as: UTF8.self)
        }
        guard text.hasPrefix("READY "), let number = Int(text.dropFirst(6).trimmingCharacters(in: .whitespacesAndNewlines)) else
        {
            process.terminate()
            return nil
        }
        port = number
    }

    func stop()
    {
        if process.isRunning { process.terminate() }
    }
}

@main
enum TestMain
{
    static func main() async
    {
        //build.sh passes the Tests folder
        TestRun.testsFolder = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : FileManager.default.currentDirectoryPath + "/Tests"

        runJSONTests()
        runSSETests()
        runChatStreamTests()
        runChatRequestTests()
        runSamplingDefaultsTests()
        runReplyControlTests()
        runConversationTests()
        runGGUFTests()
        runFitTests()
        runEngineTests()
        runHuggingFaceTests()
        runSkillTests()
        runMCPProtocolTests()
        runToolPolicyTests()
        runFileToolTests()
        runStorageTests()
        runMarkdownTests()
        runCodeFileTests()
        runModelPathTests()
        runLibraryTests()
        runShellTests()
        runSetupTests()
        runDataMoveTests()
        runPanelTests()
        runDownloadPlannerTests()
        await runDownloadLiveTests()
        runChecksumTests()
        await runSplitDownloadTests()
        runDiscoverTests()
        await runDiscoverHubTests()
        await runMCPLiveTests()
        await runEngineLaneTests()
        runLayeringWordsTests()
        await runSecondEngineTests()
        runExpertLayeringTests()
        runDiskTests()
        runAnyModelTests()
        runEngineRecoveryTests()
        await runScreenKeeperTests()
        await runCommandResolverTests()
        await runChatLoopTests()
        runPictureTests()
        await runDocumentTests()
        runLoadingTests()
        runChatChoiceTests()
        runModelNameTests()
        runPresetTests()
        runModelPickTests()
        runPageWordsTests()
        await runUpdateTests()
        await runUpdateInstallTests()

        print()
        print("\(TestRun.passed) passed, \(TestRun.failed) failed")
        exit(TestRun.failed == 0 ? 0 : 1)
    }
}

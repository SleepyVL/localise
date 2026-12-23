import Foundation

//Reads what the process is holding from pmset
private func heldByThisProcess() -> String
{
    let task = Process()
    let pipe = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    task.arguments = ["-g", "assertions"]
    task.standardOutput = pipe
    guard (try? task.run()) != nil else { return "" }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let mine = "pid \(ProcessInfo.processInfo.processIdentifier)("
    return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.contains(mine) }.joined(separator: "\n")
}

func runScreenKeeperTests() async
{
    test("Screen: what is held, and when")
    {
        expectEqual(ScreenKeeper.wanted(writing: false, waitingForYou: false, needsScreen: true), .nothing)
        expectEqual(ScreenKeeper.wanted(writing: true, waitingForYou: false, needsScreen: true), .screenOn)
        expectEqual(ScreenKeeper.wanted(writing: true, waitingForYou: false, needsScreen: false), .awake)
        expectEqual(ScreenKeeper.wanted(writing: true, waitingForYou: true, needsScreen: true), .nothing, "a tool waiting for you may wait all night")
    }

    await asyncTest("Screen: macOS holds it during a reply and lets go afterwards")
    {
        let keeper = await ScreenKeeper()
        await keeper.update(writing: true, waitingForYou: false)
        let during = heldByThisProcess()
        expect(during.contains("Localise is writing a reply"), during)
        expectEqual(during.contains("PreventUserIdleDisplaySleep"), ScreenKeeper.NEEDS_SCREEN, during)
        await keeper.update(writing: true, waitingForYou: true)
        expect(!heldByThisProcess().contains("Localise"), "let go while waiting for you")
        await keeper.update(writing: true, waitingForYou: false)
        await keeper.update(writing: false, waitingForYou: false)
        expect(!heldByThisProcess().contains("Localise"), "let go at the end")
    }
}

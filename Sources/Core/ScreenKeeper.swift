import Foundation

//Keeps the Mac awake during a reply. Intel Macs slow down a lot with the screen off, so that stays on too
@MainActor
final class ScreenKeeper
{
    enum Hold: Equatable
    {
        case nothing
        case awake
        case screenOn
    }

    private var activity: NSObjectProtocol?
    private(set) var hold = Hold.nothing

    #if arch(x86_64)
    nonisolated static let NEEDS_SCREEN = true
    #else
    nonisolated static let NEEDS_SCREEN = false
    #endif

    nonisolated static func wanted(writing: Bool, waitingForYou: Bool, needsScreen: Bool = NEEDS_SCREEN) -> Hold
    {
        guard writing, !waitingForYou else { return .nothing }
        return needsScreen ? .screenOn : .awake
    }

    func update(writing: Bool, waitingForYou: Bool)
    {
        let next = ScreenKeeper.wanted(writing: writing, waitingForYou: waitingForYou)
        guard next != hold else { return }
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        hold = next
        guard next != .nothing else { return }
        var options: ProcessInfo.ActivityOptions = .userInitiated
        if next == .screenOn { options.insert(.idleDisplaySleepDisabled) }
        activity = ProcessInfo.processInfo.beginActivity(options: options, reason: "Localise is writing a reply")
    }
}

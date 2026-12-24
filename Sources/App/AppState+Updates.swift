import Foundation
import AppKit

enum UpdateCheck: Equatable
{
    case notYet
    case asking
    case unreachable
    case answered
}

extension AppState
{
    static let UPDATES_EVERY: Double = 24 * 60 * 60
    static let UPDATES_RETRY: Double = 60 * 60 //After GitHub could not be reached

    static let version = AppVersion(AppInfo.version)!
    static let changes = Bundle.main.url(forResource: "CHANGES", withExtension: "md").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""

    //Asks when the app opens and then once a day
    func watchForUpdates()
    {
        updateTask?.cancel()
        guard settings.checksForUpdates else { return }
        updateTask = Task
        { [weak self] in
            while !Task.isCancelled
            {
                await self?.checkForUpdates()
                let pause = self?.updateCheck == .unreachable ? AppState.UPDATES_RETRY : AppState.UPDATES_EVERY
                try? await Task.sleep(for: .seconds(pause), clock: .continuous)
            }
        }
    }

    func checkForUpdates() async
    {
        guard updateCheck != .asking else { return }
        updateCheck = .asking
        guard let found = await ReleaseFeed.fetch() else
        {
            updateCheck = .unreachable
            return
        }
        releases = found
        updateCheck = .answered
    }

    //Asked for by hand, so there is always an answer
    func checkFromMenu() async
    {
        await checkForUpdates()
        WindowKeeper.shared.openIfMissing()
        if let newer = newerVersion, updateCheck == .answered { shownNews = newer }
        else { updateAnswer = updateWords }
    }

    var newerVersion: UpdateNews? { UpdateNews.available(releases, current: AppState.version) }

    //The small box. A version that was put away does not come back, but the next one does
    var updateNews: UpdateNews?
    {
        if settings.checksForUpdates, let newer = newerVersion, newer.version > (AppVersion(settings.skippedVersion) ?? AppState.version) { return newer }
        guard settings.lastVersion != AppInfo.version else { return nil }
        let before = AppVersion(settings.lastVersion)
        guard before == nil || before! < AppState.version else { return nil }
        return UpdateNews.here(AppState.changes, current: AppState.version, before: before)
    }

    var newsOfThisVersion: UpdateNews? { UpdateNews.here(AppState.changes, current: AppState.version, before: nil) }

    func putAway(_ news: UpdateNews)
    {
        if news.download == nil { settings.lastVersion = AppInfo.version }
        else { settings.skippedVersion = news.version.text }
    }

    func download(_ news: UpdateNews)
    {
        guard let link = news.download else { return }
        NSWorkspace.shared.open(link)
        fetchedVersion = news.version
    }

    var updateWords: String
    {
        switch updateCheck
        {
        case .asking: return "Asking GitHub…"
        case .unreachable: return "GitHub could not be reached. Try again later."
        case .answered: return newerVersion.map { "\($0.title). You have \(AppInfo.version)." } ?? "You have the newest version."
        case .notYet: return "Asks GitHub when \(AppInfo.name) opens and once a day. Nothing about you or your chats is sent."
        }
    }
}

import Foundation
import AppKit

enum UpdateCheck: Equatable
{
    case notYet
    case asking
    case unreachable
    case answered
}

enum UpdateStage: Equatable
{
    case downloading(Double)
    case ready
    case preparing
    case waiting(String) //For a reply or a download to finish
    case failed(String)

    var underWay: Bool
    {
        if case .failed = self { return false }
        return true
    }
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
        guard updateCheck != .asking, updateStage?.underWay != true else { return }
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
        if updateStage != nil, let newer = newerVersion { return newer }
        if settings.checksForUpdates, let newer = newerVersion, newer.version > (AppVersion(settings.skippedVersion) ?? AppState.version) { return newer }
        guard settings.lastVersion != AppInfo.version else { return nil }
        let before = AppVersion(settings.lastVersion)
        guard before == nil || before! < AppState.version else { return nil }
        return UpdateNews.here(AppState.changes, current: AppState.version, before: before)
    }

    var newsOfThisVersion: UpdateNews? { UpdateNews.here(AppState.changes, current: AppState.version, before: nil) }

    func putAway(_ news: UpdateNews)
    {
        guard updateStage != .preparing else { return }
        if news.download != nil
        {
            stopUpdate()
            if updateStage == .ready { stopUpdate() }
        }
        if news.download == nil { settings.lastVersion = AppInfo.version }
        else { settings.skippedVersion = news.version.text }
    }

    func download(_ news: UpdateNews)
    {
        guard let link = news.download else { return }
        updateStage = nil
        NSWorkspace.shared.open(link)
        fetchedVersion = news.version
    }

    //Only a copy with a Developer ID can tell that a new version comes from the same maker
    static var updateRules = UpdateRules.ofThisCopy()

    func canUpdate(to news: UpdateNews) -> Bool { AppState.updateRules != nil && news.file != nil }

    private func install(_ news: UpdateNews) -> UpdateInstall?
    {
        guard let rules = AppState.updateRules, let file = news.file else { return nil }
        return UpdateInstall(app: Bundle.main.bundleURL.realLocation, file: file, version: news.version, rules: rules)
    }

    func startUpdate(_ news: UpdateNews)
    {
        guard updateStage?.underWay != true, let install = install(news) else { return }
        if let obstacle = install.obstacle()
        {
            updateStage = .failed(obstacle.localizedDescription)
            return
        }
        let job = DownloadJob(url: install.file.url, destination: install.image, expectedBytes: install.file.bytes, expectedSHA256: install.file.sha256)
        job.onChange = { [weak self, weak job] in DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(job) } } }
        let last = updateJob
        (updateJob, updateStage) = (job, .downloading(0))
        Task
        {
            await last?.settle() //It may still be clearing up the same file
            job.start()
        }
    }

    private func follow(_ job: DownloadJob?)
    {
        guard let job, job === updateJob, case .downloading = updateStage else { return }
        switch job.state
        {
        case .finished: updateStage = .ready
        case .failed(let reason): updateStage = .failed(reason)
        default: updateStage = .downloading(job.fraction)
        }
    }

    //Also takes back a restart that is waiting, but keeps what was downloaded
    func stopUpdate()
    {
        if case .waiting = updateStage
        {
            restartTask?.cancel()
            updateStage = .ready
            return
        }
        guard updateStage != .preparing else { return }
        if updateStage == .ready { updateJob?.discard(includingFinished: true) }
        else { updateJob?.cancel() }
        updateStage = nil
    }

    //What the box says once Update was pressed. Nil means what is new
    var updateStageWords: String?
    {
        switch updateStage
        {
        case .none: return nil
        case .downloading(let fraction): return "Downloading, \(Int(fraction * 100)) per cent."
        case .ready: return "It has downloaded. \(AppInfo.name) closes and opens again as the new version.\(loadedModel == nil ? "" : " You will have to open the model again.")"
        case .preparing: return "Checking the new version…"
        case .waiting(let reason): return "\(AppInfo.name) restarts when \(reason)."
        case .failed(let reason): return "\(reason) Nothing was changed."
        }
    }

    //What a restart would cut short
    var busyWith: String?
    {
        if isGenerating { return "the reply has finished" }
        if downloads.contains(where: { $0.state.isActive }) { return "the model has downloaded" }
        if isImporting { return "the model has been copied" }
        if isLoading { return "the model has opened" }
        return nil
    }

    func restartIntoUpdate(_ news: UpdateNews)
    {
        guard updateStage == .ready, let install = install(news) else { return }
        updateStage = .preparing
        restartTask = Task
        {
            var fresh: URL?
            do
            {
                let made = try await Task.detached { try install.prepare() }.value
                fresh = made
                while let reason = busyWith
                {
                    updateStage = .waiting(reason)
                    try await Task.sleep(for: .seconds(1))
                }
                try Task.checkCancellation()
                //From here on nothing else runs, so no reply can start in between
                try install.swap(made)
                do { try UpdateFinish.start(app: install.app, old: made) }
                catch
                {
                    if let reason = UpdateInstall.exchange(made, install.app) { throw UpdateProblem.notSwapped(reason) }
                    throw error
                }
                closeForUpdate()
            }
            catch
            {
                //After a swap that could not be undone, that folder holds the only good copy
                if case .notSwapped = error as? UpdateProblem {}
                else if let fresh { try? FileManager.default.removeItem(at: fresh.deletingLastPathComponent()) }
                guard !(error is CancellationError) else { return }
                updateJob?.discard(includingFinished: true)
                updateStage = .failed(error.localizedDescription)
            }
        }
    }

    //An open sheet can stop the ordinary way of quitting
    private func closeForUpdate()
    {
        WindowKeeper.shared.saveNow()
        for window in NSApp.windows { window.orderOut(nil) }
        shutDown()
        exit(0)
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

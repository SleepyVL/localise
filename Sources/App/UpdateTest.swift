import SwiftUI
import AppKit

//Run with: LOCALISE_HOME=<scratch folder> LOCALISE_RELEASES=<Tests/stub_releases.py> Localise --self-test window updates

@MainActor
enum UpdateTest
{
    private static func check(_ passed: Bool, _ what: String) { SelfTest.check(passed, what) }

    private static func scrollers(in view: NSView?) -> [NSScrollView]
    {
        guard let view else { return [] }
        return ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap { scrollers(in: $0) }
    }

    static func run(_ window: NSWindow, _ state: AppState) async
    {
        state.settings.lastVersion = ""
        await WindowTest.pause(0.5)
        check(state.updateNews?.title == "Updated to \(AppInfo.name) \(AppInfo.version)", "after an update the box says what changed")
        WindowTest.shot(window, "updates-1-updated")
        if let news = state.updateNews { state.putAway(news) }
        check(state.updateNews == nil && AppSettings.load().lastVersion == AppInfo.version, "closing it is remembered")

        state.settings.checksForUpdates = false
        state.settings.checksForUpdates = true
        _ = await SelfTest.wait(10) { state.updateCheck == .answered }
        check(state.updateNews?.version.text == "99.0", "switching the check on asks at once and finds the newer version")
        await WindowTest.pause(0.5)
        WindowTest.shot(window, "updates-2-available")
        state.togglePanel(.sidebar)
        await WindowTest.pause(0.6)
        WindowTest.shot(window, "updates-3-no-sidebar")
        state.togglePanel(.sidebar)

        await state.checkFromMenu()
        _ = await SelfTest.wait(5) { window.attachedSheet != nil }
        await WindowTest.pause(0.5)
        if let sheet = window.attachedSheet { WindowTest.shot(sheet, "updates-4-more") }
        check(window.attachedSheet != nil, "Check for Updates… opens the whole list, as See more does")
        state.shownNews = nil
        _ = await SelfTest.wait(5) { window.attachedSheet == nil }
        state.fetchedVersion = state.updateNews?.version
        await WindowTest.pause(0.5)
        WindowTest.shot(window, "updates-5-downloaded")

        let look = (NSApp.appearance, state.settings.forceDark)
        state.settings.forceDark = false
        NSApp.appearance = NSAppearance(named: .aqua)
        state.fetchedVersion = nil
        await WindowTest.pause(0.6)
        WindowTest.shot(window, "updates-6-light")
        (NSApp.appearance, state.settings.forceDark) = look

        if let news = state.updateNews { state.putAway(news) }
        check(state.updateNews == nil && AppSettings.load().skippedVersion == "99.0", "Not now puts that version away for good")
        check(state.updateWords.hasPrefix("Localise 99.0 is available"), "Settings still has it")
        state.screen = .settings
        await WindowTest.pause(0.6)
        let pages = scrollers(in: window.contentView).filter { ($0.documentView?.frame.height ?? 0) > $0.contentView.bounds.height }
        if let page = pages.max(by: { $0.frame.width < $1.frame.width }), let whole = page.documentView
        {
            whole.scroll(NSPoint(x: 0, y: whole.isFlipped ? whole.frame.height : 0))
        }
        await WindowTest.pause(0.6)
        WindowTest.shot(window, "updates-7-settings")
        state.settings.skippedVersion = "98.0"
        check(state.updateNews?.version.text == "99.0", "a version after the one put away is offered")
        state.settings.checksForUpdates = false
        check(state.updateNews == nil, "switched off, nothing is offered")
        let found = state.releases
        setenv("LOCALISE_RELEASES", "http://127.0.0.1:9/", 1) //Nothing listens there
        await state.checkFromMenu()
        check(state.updateAnswer?.contains("could not be reached") == true, "without the internet, Check for Updates… says so")
        _ = await SelfTest.wait(5) { window.attachedSheet != nil }
        check(window.attachedSheet != nil, "and it is on the screen")
        state.updateAnswer = nil
        (state.releases, state.updateCheck) = (found.filter { $0.version <= AppState.version }, .answered)
        check(state.updateWords == "You have the newest version." && state.newerVersion == nil, "with nothing newer it says so")
        WindowTest.refreshMenus()
        check(WindowTest.item("Check for Updates…") != nil, "the app menu has Check for Updates…")
    }
}

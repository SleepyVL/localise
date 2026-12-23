import SwiftUI
import AppKit

@MainActor
final class WindowKeeper
{
    static let shared = WindowKeeper()
    static let TITLE_BAR: CGFloat = 52 //macOS only allows 28, 38 or 52 with a toolbar
    nonisolated static let SHOW_NOTE = Notification.Name("\(AppInfo.bundleID).show")

    private(set) var memory = WindowMemory.load()
    private(set) weak var window: NSWindow?
    private var saveTimer: Timer?

    private var opener: (() -> Void)?
    var drawsUnseen = false //Only set by the self-tests

    //False when closed, minimised, on another space or covered
    var isSeen: Bool
    {
        guard let window, !drawsUnseen else { return true }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    func watch(_ live: LiveReply)
    {
        live.isSeen = { WindowKeeper.shared.isSeen }
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main)
        { [weak live] _ in
            MainActor.assumeIsolated { if WindowKeeper.shared.isSeen { live?.flush() } }
        }
    }

    func setOpener(_ open: @escaping () -> Void)
    {
        opener = open
    }

    func openIfMissing()
    {
        if window == nil && !NSApp.windows.contains(where: { $0.canBecomeMain }) { opener?() }
    }

    func adopt(_ window: NSWindow)
    {
        guard self.window !== window else { return }
        self.window = window
        window.setFrameAutosaveName("") //The place is saved in the data folder instead

        //An empty toolbar makes the title bar about as tall as the app's top bar
        let toolbar = NSToolbar(identifier: "main")
        window.toolbar = toolbar
        window.toolbarStyle = .unified
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        if let saved = memory.frame,
           let fitted = WindowMemory.fitted(saved, screens: NSScreen.screens.map(\.visibleFrame),
                                            minimum: CGSize(width: LocaliseApp.MIN_WIDTH, height: LocaliseApp.MIN_HEIGHT))
        {
            window.setFrame(fitted, display: true)
        }
        let centre = NotificationCenter.default
        for button in buttons(of: window)
        {
            //macOS moves the buttons back whenever the window changes
            button.postsFrameChangedNotifications = true
            centre.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: nil)
            { [weak self] _ in
                MainActor.assumeIsolated { self?.centreButtons() }
            }
        }
        centreButtons()
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification]
        {
            centre.addObserver(forName: name, object: window, queue: .main)
            { [weak self] _ in
                MainActor.assumeIsolated { self?.noteFrame() }
            }
        }
    }

    private func buttons(of window: NSWindow) -> [NSButton]
    {
        [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
    }

    private func centreButtons()
    {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        for button in buttons(of: window)
        {
            guard let holder = button.superview else { continue }
            let place = holder.convert(button.frame, to: nil)
            let off = (window.frame.height - place.midY) - Theme.BAR_HEIGHT / 2
            if abs(off) > 0.5 { button.setFrameOrigin(NSPoint(x: button.frame.minX, y: button.frame.minY + (holder.isFlipped ? -off : off))) }
        }
    }

    //Saved once dragging stops, not on every move
    private func noteFrame()
    {
        guard let window, !window.styleMask.contains(.fullScreen) else { return } //Full screen is not a place to come back to
        memory.frame = window.frame
        saveTimer?.invalidate()
        saveTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false)
        { [weak self] _ in
            MainActor.assumeIsolated { self?.memory.save() }
        }
    }

    func setChatList(_ shown: Bool)
    {
        memory.showChatList = shown
        memory.save()
    }

    func saveNow()
    {
        saveTimer?.invalidate()
        if let window, !window.styleMask.contains(.fullScreen) { memory.frame = window.frame }
        if window != nil { memory.save() }
    }

    func show()
    {
        NSApp.unhide(nil)
        if let window
        {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    func listenForSecondCopy()
    {
        DistributedNotificationCenter.default().addObserver(forName: WindowKeeper.SHOW_NOTE, object: AppInfo.dataFolder.path,
                                                            queue: .main)
        { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
    }

    //Run by the second copy, to bring the first one forward
    nonisolated static func bringForward(processID: Int32?)
    {
        if let processID, let other = NSRunningApplication(processIdentifier: processID)
        {
            other.activate(options: [.activateAllWindows])
        }
        DistributedNotificationCenter.default().postNotificationName(SHOW_NOTE, object: AppInfo.dataFolder.path,
                                                                     userInfo: nil, deliverImmediately: true)
    }

    @discardableResult
    func focusSearch(inChats: Bool = false) -> Bool
    {
        guard let window = PickerWindow.shared.window ?? window, let root = window.contentView else { return false }
        guard let field = WindowKeeper.searchField(in: root, inChats: inChats) else { return false }
        return window.makeFirstResponder(field)
    }

    //Found by the grey prompt text, which starts with Search or Filter
    private static func searchField(in view: NSView, inChats: Bool) -> NSTextField?
    {
        if let field = view as? NSTextField, field.isEditable, !field.isHidden,
           let prompt = field.placeholderString ?? field.placeholderAttributedString?.string,
           prompt.hasPrefix("Search") || prompt.hasPrefix("Filter"), (prompt == ChatList.SEARCH_PROMPT) == inChats
        {
            return field
        }
        for child in view.subviews
        {
            if let found = searchField(in: child, inChats: inChats) { return found }
        }
        return nil
    }
}

//Set on the whole app, as preferredColorScheme leaves the page dark when it is turned off
@MainActor
enum AppLook
{
    static var system: NSAppearance? //nil is the Mac's own

    static func apply(alwaysDark: Bool)
    {
        NSApp?.appearance = alwaysDark ? NSAppearance(named: .darkAqua) : system
    }
}

struct WindowHook: NSViewRepresentable
{
    final class HookView: NSView
    {
        override func viewDidMoveToWindow()
        {
            super.viewDidMoveToWindow()
            if let window { WindowKeeper.shared.adopt(window) }
        }
    }

    func makeNSView(context: Context) -> HookView { HookView() }
    func updateNSView(_ view: HookView, context: Context) {}
}

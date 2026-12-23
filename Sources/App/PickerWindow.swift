import SwiftUI
import AppKit
import Combine

//A window of its own, so Tab, the arrow keys and VoiceOver stay inside it

@MainActor
final class PickerWindow
{
    static let shared = PickerWindow()
    static let TOP: CGFloat = 46 //Just under the model bar
    static let EDGE: CGFloat = 24
    private static let SHADOW: CGFloat = 40 //Extra space around the panel for its shadow

    private final class Panel: NSPanel
    {
        var close_: () -> Void = {}
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
        override func cancelOperation(_ sender: Any?) { close_() } //Escape
        var keys: (NSEvent) -> Bool = { _ in false }
        override func sendEvent(_ event: NSEvent)
        {
            if event.type == .keyDown, keys(event) { return }
            super.sendEvent(event)
        }
    }

    private var panel: Panel?
    private weak var parent: NSWindow?
    private var following: AnyCancellable?
    private var watchers: [NSObjectProtocol] = []
    private weak var state: AppState?
    let menuKeys = ModelMenuKeys()

    var window: NSWindow? { panel }

    static func room(in size: CGSize) -> CGSize
    {
        CGSize(width: min(PickerCard.WIDTH, size.width - EDGE * 2), height: min(PickerCard.TALLEST, size.height - TOP - EDGE))
    }

    func watch(_ state: AppState)
    {
        self.state = state
        //After the change, because opening a window makes views read the state
        following = state.$picker.removeDuplicates().receive(on: DispatchQueue.main).sink
        { [weak self, weak state] _ in
            MainActor.assumeIsolated
            {
                guard let self, let state else { return }
                if state.picker == nil { return self.close() }
                self.open(state)
                self.place()
                DispatchQueue.main.async { MainActor.assumeIsolated { self.takeCursor() } } //Once the page has been drawn
            }
        }
    }

    private func open(_ state: AppState)
    {
        guard panel == nil else { return }
        guard let parent = WindowKeeper.shared.window, parent.isVisible, parent.attachedSheet == nil else
        {
            state.closePicker()
            return
        }
        let panel = Panel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false //The card draws its own
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.title = "Choose a model" //For VoiceOver
        panel.close_ = { [weak state] in state?.closePicker() }
        panel.keys = { [weak state, menuKeys] in state?.picker == .menu && menuKeys.take($0) }
        self.panel = panel
        self.parent = parent
        place()
        let hosting = NSHostingView(rootView: PickerStage(keys: menuKeys).environmentObject(state))
        hosting.sizingOptions = [] //The window sets the size, not the content
        panel.contentView = hosting

        parent.addChildWindow(panel, ordered: .above)
        panel.makeKeyAndOrderFront(nil)

        let centre = NotificationCenter.default
        func when(_ name: Notification.Name, _ work: @escaping @MainActor () -> Void)
        {
            watchers.append(centre.addObserver(forName: name, object: parent, queue: .main) { _ in MainActor.assumeIsolated { work() } })
        }
        when(NSWindow.didResizeNotification) { [weak self] in self?.place() }
        when(NSWindow.willBeginSheetNotification) { [weak state] in state?.closePicker() }
        when(NSWindow.willCloseNotification) { [weak state] in state?.closePicker() }
        when(NSWindow.didBecomeKeyNotification) { [weak state] in state?.closePicker() } //A click in the main window
    }

    //The page's own focus is lost if it appears before the window has the keyboard
    private func takeCursor()
    {
        guard let panel, !(panel.firstResponder is NSTextView) else { return }
        func field(in view: NSView?) -> NSTextField?
        {
            guard let view else { return nil }
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        if let field = field(in: panel.contentView) { panel.makeFirstResponder(field) }
    }

    private func close()
    {
        for watcher in watchers { NotificationCenter.default.removeObserver(watcher) }
        watchers = []
        guard let panel else { return }
        self.panel = nil
        let hadKeyboard = panel.isKeyWindow
        parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
        if hadKeyboard, let parent, parent.isVisible { parent.makeKey() } //Give the cursor back, usually to the message box
    }

    static func span(of page: PickerPage?, in size: CGSize, sidebar: Bool) -> (left: CGFloat, width: CGFloat)
    {
        let room = room(in: size).width
        let width = page == .menu ? min(ModelMenu.WIDTH, room) : room
        let beside = sidebar ? Theme.SIDEBAR_WIDTH : 0
        return (max(EDGE, min(beside + (size.width - beside - width) / 2, size.width - EDGE - width)).rounded(), width)
    }

    func place()
    {
        guard let panel, let parent else { return }
        let (left, width) = Self.span(of: state?.picker, in: parent.frame.size, sidebar: state?.sidebarVisible == true)
        let height = Self.room(in: parent.frame.size).height + Self.SHADOW * 2
        panel.setFrame(NSRect(x: parent.frame.minX + left - Self.SHADOW, y: parent.frame.maxY - Self.TOP + Self.SHADOW - height,
                              width: width + Self.SHADOW * 2, height: height), display: true)
    }

    private struct PickerStage: View
    {
        @EnvironmentObject var state: AppState
        var keys: ModelMenuKeys

        var body: some View
        {
            GeometryReader
            { geometry in
                PickerCard(maxHeight: geometry.size.height - PickerWindow.SHADOW * 2, keys: keys)
                    .shadow(color: .black.opacity(0.35), radius: 18, y: 8)
                    .padding(PickerWindow.SHADOW)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .background(Color.clear.contentShape(Rectangle()).onTapGesture { state.closePicker() })
            }
        }
    }
}

import AppKit

//Keeps the window tests behind other apps and off the keyboard. --front turns it off
@MainActor
enum TestInBackground
{
    private(set) static var isOn = false
    fileprivate static weak var key: NSWindow?
    nonisolated static let LEVEL = NSWindow.Level(rawValue: NSWindow.Level.normal.rawValue - 1) //Just under normal windows

    static func start()
    {
        isOn = true
        NSApplication.shared.setActivationPolicy(.accessory) //No Dock icon, and macOS does not bring it forward
        swap(NSApplication.self, #selector(NSApplication.activate(ignoringOtherApps:)), #selector(NSApplication.testStaysBehind(ignoringOtherApps:)))
        swap(NSApplication.self, #selector(NSApplication.activate as (NSApplication) -> () -> Void), #selector(NSApplication.testStaysBehind as (NSApplication) -> () -> Void))
        swap(NSWindow.self, #selector(NSWindow.order(_:relativeTo:)), #selector(NSWindow.testOrder(_:relativeTo:)))
        swap(NSWindow.self, #selector(NSWindow.orderFrontRegardless), #selector(NSWindow.testOrderFront))
        swap(NSWindow.self, #selector(setter: NSWindow.level), #selector(NSWindow.testSetLevel(_:)))
        //Windows are only told they have the keyboard, so it is never taken from the app in use
        swap(NSWindow.self, #selector(NSWindow.makeKey), #selector(NSWindow.testMakeKey))
        swap(NSWindow.self, #selector(NSWindow.makeKeyAndOrderFront(_:)), #selector(NSWindow.testMakeKeyAndOrderFront(_:)))
        swap(NSWindow.self, #selector(getter: NSWindow.isKeyWindow), #selector(NSWindow.testIsKey))
        swap(NSApplication.self, #selector(getter: NSApplication.keyWindow), #selector(NSApplication.testKeyWindow))
    }

    private static func swap(_ type: AnyClass, _ old: Selector, _ new: Selector)
    {
        guard let first = class_getInstanceMethod(type, old), let second = class_getInstanceMethod(type, new) else
        {
            print("The self-test cannot be kept in the background on this macOS (\(old)). Add --front to run it in front.")
            exit(2)
        }
        method_exchangeImplementations(first, second)
    }
}

extension NSApplication
{
    @objc fileprivate func testStaysBehind(ignoringOtherApps: Bool) {}
    @objc fileprivate func testStaysBehind() {}
    @objc fileprivate func testKeyWindow() -> NSWindow? { TestInBackground.key }
}

//The methods are swapped, so each of these calls the real one by its own name
extension NSWindow
{
    @objc fileprivate func testOrder(_ place: NSWindow.OrderingMode, relativeTo other: Int)
    {
        if place != .out
        {
            testSetLevel(TestInBackground.LEVEL)
            ignoresMouseEvents = true //The user's pointer must not affect the test
        }
        testOrder(place, relativeTo: other)
        if place == .out, TestInBackground.key === self
        {
            TestInBackground.key = nil
            resignKey()
        }
    }

    @objc fileprivate func testMakeKey()
    {
        guard canBecomeKey, TestInBackground.key !== self else { return }
        let last = TestInBackground.key
        TestInBackground.key = self
        last?.resignKey()
        becomeKey()
    }

    @objc fileprivate func testMakeKeyAndOrderFront(_ sender: Any?)
    {
        orderFrontRegardless()
        makeKey()
    }

    @objc fileprivate func testIsKey() -> Bool { TestInBackground.key === self }

    @objc fileprivate func testOrderFront()
    {
        testSetLevel(TestInBackground.LEVEL)
        ignoresMouseEvents = true
        testOrderFront()
    }

    @objc fileprivate func testSetLevel(_ level: NSWindow.Level)
    {
        testSetLevel(TestInBackground.LEVEL)
    }
}

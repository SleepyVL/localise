import SwiftUI
import AppKit

//Every colour, size and font. Each colour has a dark and a light value

enum Theme
{
    //Only set by the gallery, to draw Increase Contrast without changing the Mac's setting
    static var contrastOverride: Bool? = nil

    //Only set by the snapshots, so moving parts are drawn still
    static var stillOverride = false

    //Asks for Increase Contrast directly, because an appearance made by name does not carry it
    private static func dynamic(dark: UInt32, light: UInt32, darkContrast: UInt32? = nil, lightContrast: UInt32? = nil) -> Color
    {
        Color(nsColor: NSColor(name: nil)
        { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let moreContrast = contrastOverride ?? NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            if isDark { return NSColor(hex: moreContrast ? darkContrast ?? dark : dark) }
            return NSColor(hex: moreContrast ? lightContrast ?? light : light)
        })
    }

    static let chrome = dynamic(dark: 0x1A1A1B, light: 0xE6E6E7) //Behind everything else
    static let sidebar = dynamic(dark: 0x1F1F20, light: 0xEEEEEF) //Side panes, code and logs
    static let window = dynamic(dark: 0x252526, light: 0xF9F9F9) //Main content
    static let raised = dynamic(dark: 0x2E2E30, light: 0xFFFFFF) //Fields, buttons and your own messages
    static let hover = dynamic(dark: 0x363639, light: 0xE4E4E6)
    static let selected = dynamic(dark: 0x3F3F43, light: 0xD8D8DB)
    static let line = dynamic(dark: 0x38383A, light: 0xD7D7D9, darkContrast: 0x505054, lightContrast: 0xB6B6BA)
    static let lineStrong = dynamic(dark: 0x4D4D51, light: 0xB6B6BA)

    static let text = dynamic(dark: 0xEDEDEE, light: 0x1A1A1B)
    static let secondary = dynamic(dark: 0xB9B9BD, light: 0x4C4C50)
    static let tertiary = dynamic(dark: 0xABABB0, light: 0x5D5D62, darkContrast: 0xB9B9BD, lightContrast: 0x4C4C50) //Captions and units
    static let disabled = dynamic(dark: 0x6C6C71, light: 0xA4A4A8)

    private static let ACCENT: (dark: UInt32, light: UInt32) = (0x7DB0FF, 0x1A58B8)
    static let accent = dynamic(dark: ACCENT.dark, light: ACCENT.light) //Primary button, focus, progress and links
    static let accentPressed = dynamic(dark: 0x6399EC, light: 0x154892)
    static let onAccent = dynamic(dark: 0x0C1C36, light: 0xFFFFFF) //Text on the accent
    static let good = dynamic(dark: 0x6FD595, light: 0x0E6A31)
    static let warn = dynamic(dark: 0xF2BC5A, light: 0x7F4E00)
    static let bad = dynamic(dark: 0xFF8A80, light: 0xB0221D)

    static let labelBlue = dynamic(dark: 0xA3C7FF, light: 0x1B4F9C)
    static let labelBlueFill = dynamic(dark: 0x2A3A56, light: 0xDCE8FB)
    static let labelAmber = dynamic(dark: 0xF2C14E, light: 0x744700)
    static let labelAmberFill = dynamic(dark: 0x40361B, light: 0xFAEDCB)

    //Behind a sheet
    static let scrim = Color(nsColor: NSColor(name: nil)
    { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.black.withAlphaComponent(isDark ? 0.45 : 0.25)
    })

    static func accent(in scheme: ColorScheme) -> Color { Color(nsColor: NSColor(hex: scheme == .dark ? ACCENT.dark : ACCENT.light)) }

    static func tint(_ colour: Color) -> Color
    {
        colour.opacity(0.12)
    }

    static let focusRing = accent.opacity(0.6)

    static let BAR_HEIGHT: CGFloat = 48
    static let RAIL_WIDTH: CGFloat = 48
    static let SIDEBAR_WIDTH: CGFloat = 248
    static let PAGE_WIDTH: CGFloat = 860
    static let PAGE_INSET: CGFloat = 28
    static let BUTTON: CGFloat = 30
    static let PAGE_ROW: CGFloat = 56
    static let PANE_HEADER: CGFloat = 52
    static let SUB_HEADER: CGFloat = 38
    static let CONTROL: CGFloat = 26
    static let CONTROL_SMALL: CGFloat = 22
    static let CONTROL_INSET: CGFloat = 10 //8 when small
    static let PART_GAP: CGFloat = 7
    static let ROW: CGFloat = 28
    static let ROW_TALL: CGFloat = 40
    static let ROW_DOUBLE: CGFloat = 44 //Two lines and a switch
    static let VALUE_ROW: CGFloat = 22
    static let TABLE_HEADER: CGFloat = 24
    static let TABLE_ROW: CGFloat = 30
    static let BADGE: CGFloat = 18
    static let DOT: CGFloat = 6
    static let LIST_WIDTH: CGFloat = 240
    static let INSPECTOR_WIDTH: CGFloat = 296
    static let COLUMN_WIDTH: CGFloat = 760 //Reading column in the transcript

    static let RADIUS_SMALL: CGFloat = 4 //Badges and inline code
    static let RADIUS: CGFloat = 6 //Controls and rows
    static let RADIUS_CARD: CGFloat = 12 //Cards and the model menu
    static let RADIUS_COMPOSER: CGFloat = 16
    static let RADIUS_LARGE: CGFloat = 10 //Composer, sheets and popovers

    static let SPACE: (xxs: CGFloat, xs: CGFloat, s: CGFloat, m: CGFloat, l: CGFloat, xl: CGFloat, xxl: CGFloat)
        = (2, 4, 6, 8, 12, 16, 24)

    static let ICON: (rail: CGFloat, top: CGFloat, bar: CGFloat, row: CGFloat, inline: CGFloat, small: CGFloat, empty: CGFloat)
        = (16, 15, 13, 12, 11, 10, 20)

    //Numbers, file names, code and logs are monospaced
    static let pageTitle = Font.system(size: 22, weight: .semibold)
    static let cardTitle = Font.system(size: 16, weight: .semibold)
    static let reading = Font.system(size: 14)
    static let title = Font.system(size: 15, weight: .semibold)
    static let heading = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let label = Font.system(size: 12)
    static let labelStrong = Font.system(size: 12, weight: .medium)
    static let caption = Font.system(size: 11)
    static let captionStrong = Font.system(size: 11, weight: .medium)
    static let micro = Font.system(size: 10, weight: .semibold)
    static let code = Font.system(size: 12, design: .monospaced)
    static let codeStrong = Font.system(size: 12, weight: .medium, design: .monospaced)
    static let figure = Font.system(size: 11, design: .monospaced)

    static let TITLE_KERNING: CGFloat = -0.2
    static let MICRO_KERNING: CGFloat = 0.6

    //Keep everything under 0.3 seconds
    static let PANEL = Animation.spring(response: 0.28, dampingFraction: 1)
    static let QUICK = Animation.easeOut(duration: 0.12)
    static let FADE = Animation.easeOut(duration: 0.15)

    static func colour(for verdict: FitVerdict) -> Color
    {
        switch verdict
        {
        case .fitsOnGPU: return good
        case .partlyOnCPU: return warn
        case .tooBig: return bad
        }
    }

    //A full card that was planned is not a warning
    static func colour(forLevel fraction: Double, expected: Bool = false) -> Color
    {
        if fraction > 1 { return bad }
        if expected { return good }
        return fraction >= 0.8 ? warn : good
    }
}

extension NSColor
{
    //From 0xRRGGBB
    convenience init(hex: UInt32)
    {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension View
{
    func titleText() -> some View
    {
        font(Theme.title).kerning(Theme.TITLE_KERNING)
    }

    func microText() -> some View
    {
        font(Theme.micro).kerning(Theme.MICRO_KERNING).textCase(.uppercase)
    }
}

//A native menu keeps the colour it was made with until its tint changes, so light and dark need different tints
private struct AccentTint: ViewModifier
{
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View { content.tint(Theme.accent(in: scheme)) }
}

extension View
{
    func accentTint() -> some View { modifier(AccentTint()) }
}

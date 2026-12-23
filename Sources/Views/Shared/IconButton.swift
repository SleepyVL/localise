import SwiftUI

//The help text is also what VoiceOver reads

struct IconButton: View
{
    enum Size
    {
        case row
        case header
        case bar
        case top

        var side: CGFloat { self == .top ? Theme.BUTTON : (self == .bar ? Theme.CONTROL : Theme.CONTROL_SMALL) }
        var symbol: CGFloat { self == .row ? Theme.ICON.row : (self == .top ? Theme.ICON.top : Theme.ICON.bar) }
        var radius: CGFloat { self == .bar || self == .top ? Theme.RADIUS : Theme.RADIUS_SMALL }
    }

    var symbol: String
    var help: String
    var colour: Color = Theme.secondary
    var hoverColour: Color = Theme.text
    var size: Size = .row
    var on = false
    var forced: ControlState? = nil
    var action: () -> Void
    //Its own focus, so a button in a focused list does not light up with the list
    @FocusState private var focused: Bool

    var body: some View
    {
        Button(action: action)
        {
            Image(systemName: symbol)
        }
        .buttonStyle(IconButtonStyle(colour: colour, hoverColour: hoverColour, size: size, on: on, forced: forced, focused: focused))
        .focused($focused)
        .focusEffectDisabled() //The style draws its own ring
        .help(help)
        .accessibilityLabel(help)
    }
}

private struct IconButtonStyle: ButtonStyle
{
    var colour: Color
    var hoverColour: Color
    var size: IconButton.Size
    var on: Bool
    var forced: ControlState?
    var focused: Bool

    func makeBody(configuration: Configuration) -> some View
    {
        IconBox(configuration: configuration, colour: colour, hoverColour: hoverColour, size: size, on: on, forced: forced, focused: focused)
    }
}

private struct IconBox: View
{
    let configuration: ButtonStyleConfiguration
    var colour: Color
    var hoverColour: Color
    var size: IconButton.Size
    var on: Bool
    var forced: ControlState?
    var focused: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var state: ControlState
    {
        if let forced { return forced }
        if !isEnabled { return .disabled }
        if configuration.isPressed { return .pressed }
        return hovering ? .hover : .idle
    }

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: size.radius, style: .continuous)
        configuration.label
            .font(.system(size: size.symbol, weight: .medium))
            .foregroundStyle(symbolColour)
            .frame(width: size.side, height: size.side)
            .background(fill, in: shape)
            .overlay(FocusRing(shown: forced == .focused || (forced == nil && focused && isEnabled), radius: size.radius))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }

    private var symbolColour: Color
    {
        switch state
        {
        case .disabled: return Theme.disabled
        case .hover, .pressed: return hoverColour
        case .idle, .focused: return on ? hoverColour : colour
        }
    }

    private var fill: Color
    {
        if state == .pressed || on { return Theme.selected }
        return state == .hover ? Theme.hover : .clear
    }
}

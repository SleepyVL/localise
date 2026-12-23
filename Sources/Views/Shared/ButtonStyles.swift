import SwiftUI

//The three button styles. One primary button per window at most

struct PrimaryButtonStyle: ButtonStyle
{
    var small = false
    var large = false
    var forced: ControlState? = nil

    func makeBody(configuration: Configuration) -> some View
    {
        ButtonBox(configuration: configuration, kind: .primary, colour: Theme.onAccent, small: small, large: large, forced: forced)
    }
}

struct StandardButtonStyle: ButtonStyle
{
    var colour: Color = Theme.text
    var small = false
    var large = false
    var capsule = false
    var forced: ControlState? = nil

    func makeBody(configuration: Configuration) -> some View
    {
        ButtonBox(configuration: configuration, kind: .standard, colour: colour, small: small, large: large, capsule: capsule, forced: forced)
    }
}

struct BareButtonStyle: ButtonStyle
{
    var colour: Color = Theme.secondary
    var boxed = false
    var small = true
    var forced: ControlState? = nil

    func makeBody(configuration: Configuration) -> some View
    {
        ButtonBox(configuration: configuration, kind: boxed ? .bareBoxed : .bare, colour: colour, small: small, forced: forced)
    }
}

//One view draws all three styles so they stay the same
private struct ButtonBox: View
{
    enum Kind
    {
        case primary
        case standard
        case bare
        case bareBoxed
    }

    let configuration: ButtonStyleConfiguration
    var kind: Kind
    var colour: Color
    var small: Bool
    var large = false
    var capsule = false
    var forced: ControlState?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @State private var hovering = false

    private var state: ControlState
    {
        if let forced { return forced }
        if !isEnabled { return .disabled }
        if configuration.isPressed { return .pressed }
        return hovering ? .hover : .idle
    }

    private var focused: Bool
    {
        forced == .focused || (forced == nil && isFocused && isEnabled)
    }

    private var height: CGFloat { large ? Theme.BUTTON : small ? Theme.CONTROL_SMALL : Theme.CONTROL }
    private var radius: CGFloat { capsule ? height / 2 : Theme.RADIUS }

    var body: some View
    {
        //A continuous corner this large does not draw as a half circle
        let shape = RoundedRectangle(cornerRadius: radius, style: capsule ? .circular : .continuous)
        if kind == .bare
        {
            configuration.label
                .lineLimit(1)
                .foregroundStyle(textColour)
                .contentShape(Rectangle())
                .overlay(FocusRing(shown: focused, radius: Theme.RADIUS_SMALL))
                .onHover { hovering = $0 }
        }
        else
        {
            configuration.label
                .font(large ? Theme.body.weight(.medium) : Theme.labelStrong)
                .lineLimit(1)
                .foregroundStyle(textColour)
                .padding(.horizontal, large ? Theme.SPACE.l : small ? Theme.SPACE.m : Theme.CONTROL_INSET)
                .frame(height: height)
                .background(fill, in: shape)
                .overlay(shape.fill(Color.white.opacity(kind == .primary && state == .hover ? 0.08 : 0)))
                .overlay(shape.strokeBorder(border, lineWidth: 1))
                .overlay(FocusRing(shown: focused, radius: radius, circular: capsule))
                .contentShape(shape)
                .onHover { hovering = $0 }
        }
    }

    private var textColour: Color
    {
        if state == .disabled { return Theme.disabled }
        switch kind
        {
        case .primary, .standard: return colour
        case .bare, .bareBoxed: return state == .hover || state == .pressed ? Theme.text : colour
        }
    }

    private var fill: Color
    {
        switch kind
        {
        case .primary:
            if state == .disabled { return Theme.hover }
            return state == .pressed ? Theme.accentPressed : Theme.accent
        case .standard:
            if state == .pressed { return Theme.selected }
            return state == .hover ? Theme.hover : Theme.raised
        case .bare, .bareBoxed:
            if state == .pressed { return Theme.selected }
            return state == .hover ? Theme.hover : .clear
        }
    }

    private var border: Color
    {
        guard kind == .standard else { return .clear }
        return state == .disabled ? Theme.line : Theme.lineStrong
    }
}

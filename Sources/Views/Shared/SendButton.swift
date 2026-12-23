import SwiftUI

//Turns into a stop button while a reply is being written

struct SendButton: View
{
    static let SIDE: CGFloat = 30

    var stopping = false
    var forced: ControlState? = nil
    var action: () -> Void

    var body: some View
    {
        Button(action: action)
        {
            Image(systemName: stopping ? "stop.fill" : "arrow.up")
        }
        .buttonStyle(SendButtonStyle(stopping: stopping, forced: forced))
        .focusEffectDisabled()
        .help(stopping ? "Stop (Cmd .)" : "Send (Return). Shift and Return adds a line.")
        .accessibilityLabel(stopping ? "Stop" : "Send")
    }
}

private struct SendButtonStyle: ButtonStyle
{
    var stopping: Bool
    var forced: ControlState?

    func makeBody(configuration: Configuration) -> some View
    {
        SendBox(configuration: configuration, stopping: stopping, forced: forced)
    }
}

private struct SendBox: View
{
    let configuration: ButtonStyleConfiguration
    var stopping: Bool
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

    var body: some View
    {
        let shape = Circle()
        configuration.label
            .font(.system(size: stopping ? Theme.ICON.small : Theme.ICON.bar, weight: .bold))
            .foregroundStyle(symbolColour)
            .frame(width: SendButton.SIDE, height: SendButton.SIDE)
            .background(fill, in: shape)
            .overlay(shape.fill(Color.white.opacity(state == .hover ? 0.08 : 0)))
            .overlay(FocusRing(shown: forced == .focused || (forced == nil && isFocused && isEnabled), radius: SendButton.SIDE / 2))
            .contentShape(shape)
            .onHover { hovering = $0 }
    }

    private var symbolColour: Color
    {
        if state == .disabled { return Theme.disabled }
        return stopping ? Theme.text : Theme.onAccent
    }

    private var fill: Color
    {
        if state == .disabled { return Theme.hover }
        if stopping { return Theme.selected }
        return state == .pressed ? Theme.accentPressed : Theme.accent
    }
}

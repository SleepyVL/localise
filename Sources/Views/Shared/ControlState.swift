import SwiftUI

//Controls work out their own state. The gallery passes one in to draw it

enum ControlState
{
    case idle
    case hover
    case pressed
    case focused
    case disabled
}

struct RowState: Equatable
{
    var hovered = false
    var selected = false
}

private struct RowStateKey: EnvironmentKey
{
    static let defaultValue = RowState()
}

extension EnvironmentValues
{
    var rowState: RowState
    {
        get { self[RowStateKey.self] }
        set { self[RowStateKey.self] = newValue }
    }
}

//Drawn outside the control's frame, so it takes no room
struct FocusRing: View
{
    var shown: Bool
    var radius: CGFloat = Theme.RADIUS
    var circular = false

    var body: some View
    {
        RoundedRectangle(cornerRadius: radius + 4, style: circular ? .circular : .continuous)
            .strokeBorder(Theme.focusRing, lineWidth: 2)
            .padding(-4)
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(false)
    }
}

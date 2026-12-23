import SwiftUI

struct MiniSwitch: View
{
    @Binding var isOn: Bool
    var help: String

    var body: some View
    {
        Toggle("", isOn: $isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .tint(Theme.accent)
            .help(help)
            .accessibilityLabel(help)
    }
}

struct SwitchRow<Content: View, Controls: View>: View
{
    @Binding var isOn: Bool
    var selected: Bool
    var height: CGFloat = Theme.ROW_DOUBLE
    var switchHelp: String
    var forced: ControlState? = nil
    var action: () -> Void
    @ViewBuilder var content: Content
    @ViewBuilder var controls: Controls

    var body: some View
    {
        ListRow(selected: selected, height: height, forced: forced, action: action)
        {
            content
            Spacer(minLength: 0)
            //A hidden copy of the controls, so the text stops where the real ones begin
            trailing.hidden().allowsHitTesting(false).accessibilityHidden(true)
        }
        .overlay(alignment: .trailing)
        {
            //Drawn over the row and not inside its button, so each gets its own clicks
            trailing.padding(.trailing, Theme.SPACE.s + Theme.SPACE.m)
        }
    }

    private var trailing: some View
    {
        HStack(spacing: Theme.SPACE.xs)
        {
            controls
            MiniSwitch(isOn: $isOn, help: switchHelp)
        }
    }
}

extension SwitchRow where Controls == EmptyView
{
    init(isOn: Binding<Bool>, selected: Bool, height: CGFloat = Theme.ROW_DOUBLE, switchHelp: String, forced: ControlState? = nil,
         action: @escaping () -> Void, @ViewBuilder content: () -> Content)
    {
        self.init(isOn: isOn, selected: selected, height: height, switchHelp: switchHelp, forced: forced, action: action, content: content, controls: { EmptyView() })
    }
}

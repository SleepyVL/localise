import SwiftUI

//A list with hover, selection and keyboard control, which onTapGesture rows do not have

struct ListFocusAction
{
    var take: () -> Void = {}

    func callAsFunction()
    {
        take()
    }
}

private struct ListFocusKey: EnvironmentKey
{
    static let defaultValue = ListFocusAction()
}

extension EnvironmentValues
{
    var takeListFocus: ListFocusAction
    {
        get { self[ListFocusKey.self] }
        set { self[ListFocusKey.self] = newValue }
    }
}

struct KeyList<ID: Hashable, Content: View>: View
{
    var order: [ID]
    @Binding var selection: ID?
    var onActivate: ((ID) -> Void)? = nil
    var onDelete: ((ID) -> Void)? = nil
    @ViewBuilder var content: Content
    @FocusState private var focused: Bool

    var body: some View
    {
        ScrollViewReader
        { proxy in
            ScrollView
            {
                LazyVStack(alignment: .leading, spacing: 0) { content }
                    .padding(.bottom, Theme.SPACE.s)
            }
            .environment(\.takeListFocus, ListFocusAction { focused = true })
            .focusable()
            .focusEffectDisabled() //The selected row already shows the focus
            .focused($focused)
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { _ in move(-1, proxy) }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { _ in move(1, proxy) }
            .onKeyPress(.return) { act(onActivate) }
            .onDeleteCommand(perform: onDelete == nil ? nil : { _ = act(onDelete) })
        }
    }

    //Stops at the ends. With nothing selected, Down starts at the top and Up at the bottom
    static func step(from current: ID?, in order: [ID], by offset: Int) -> ID?
    {
        guard !order.isEmpty else { return nil }
        guard let current, let index = order.firstIndex(of: current) else
        {
            return offset > 0 ? order.first : order.last
        }
        return order[min(order.count - 1, max(0, index + offset))]
    }

    private func move(_ offset: Int, _ proxy: ScrollViewProxy) -> KeyPress.Result
    {
        guard let next = Self.step(from: selection, in: order, by: offset) else { return .ignored }
        selection = next
        proxy.scrollTo(next)
        return .handled
    }

    private func act(_ action: ((ID) -> Void)?) -> KeyPress.Result
    {
        //A search can hide the selected row, so never open or delete one that is not shown
        guard let action, let selection, order.contains(selection) else { return .ignored }
        action(selection)
        return .handled
    }
}

struct ListRow<Content: View>: View
{
    var selected: Bool
    var height: CGFloat = Theme.ROW
    var hairline = false
    var forced: ControlState? = nil
    var action: () -> Void
    var onDoubleClick: (() -> Void)? = nil
    @ViewBuilder var content: Content
    @Environment(\.takeListFocus) private var takeListFocus

    var body: some View
    {
        //Listening for a double click slows down single clicks, so only do it where needed
        if let onDoubleClick { button.simultaneousGesture(TapGesture(count: 2).onEnded { onDoubleClick() }) }
        else { button }
    }

    private var button: some View
    {
        Button
        {
            takeListFocus()
            action()
        }
        label:
        {
            HStack(spacing: Theme.SPACE.m) { content }
        }
        .buttonStyle(ListRowStyle(selected: selected, height: height, hairline: hairline, forced: forced))
        .focusable(false) //Tab stops once for the whole list, not on every row
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ListRowStyle: ButtonStyle
{
    var selected: Bool
    var height: CGFloat
    var hairline: Bool
    var forced: ControlState?

    func makeBody(configuration: Configuration) -> some View
    {
        ListRowBox(configuration: configuration, selected: selected, height: height, hairline: hairline, forced: forced)
    }
}

private struct ListRowBox: View
{
    let configuration: ButtonStyleConfiguration
    var selected: Bool
    var height: CGFloat
    var hairline: Bool
    var forced: ControlState?
    @State private var hovering = false

    var body: some View
    {
        let hovered = forced == .hover || (forced == nil && hovering)
        let pressed = forced == .pressed || (forced == nil && configuration.isPressed)
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        configuration.label
            .environment(\.rowState, RowState(hovered: hovered, selected: selected))
            .padding(.horizontal, Theme.SPACE.m)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: height)
            .background(selected || pressed ? Theme.selected : (hovered ? Theme.hover : .clear), in: shape)
            .contentShape(shape)
            .onHover { hovering = $0 }
            .padding(.horizontal, Theme.SPACE.s)
            .overlay(alignment: .bottom) { if hairline { Hairline().padding(.horizontal, 14) } }
    }
}

struct RowTitle: View
{
    var text: String
    var font: Font = Theme.label
    var bright = false
    @Environment(\.rowState) private var row

    var body: some View
    {
        Text(text)
            .font(font)
            .foregroundStyle(bright || row.selected ? Theme.text : Theme.secondary)
            .lineLimit(1)
            .truncationMode(.tail)
    }
}

//Tertiary text is too faint on a selected row in light mode
struct RowFigure: View
{
    var text: String
    var font: Font = Theme.figure
    @Environment(\.rowState) private var row

    var body: some View
    {
        Text(text)
            .font(font)
            .foregroundStyle(row.selected ? Theme.secondary : Theme.tertiary)
            .lineLimit(1)
    }
}

struct ListGroupTitle: View
{
    var text: String

    var body: some View
    {
        SectionTitle(text: text)
            .padding(.horizontal, 14)
            .padding(.bottom, Theme.SPACE.xs)
            .frame(height: Theme.TABLE_HEADER, alignment: .bottom)
    }
}

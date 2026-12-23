import SwiftUI

struct SearchField: View
{
    static let PAGE: CGFloat = 36
    @Binding var text: String
    var prompt: String
    var height: CGFloat = 24
    var busy = false
    var onSubmit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            Image(systemName: "magnifyingglass").font(.system(size: Theme.ICON.inline, weight: .medium)).foregroundStyle(Theme.tertiary)
            TextField("", text: $text, prompt: Text(prompt).foregroundStyle(Theme.tertiary))
                .textFieldStyle(.plain)
                .font(height == Self.PAGE ? Theme.body : Theme.label)
                .foregroundStyle(Theme.text)
                .focused($focused)
                .onSubmit(onSubmit)
            if busy { ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 12, height: 12) }
            else if !text.isEmpty
            {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: Theme.ICON.inline)) }
                    .buttonStyle(BareButtonStyle(colour: Theme.tertiary))
                    .help("Clear")
                    .accessibilityLabel("Clear")
            }
        }
        .padding(.horizontal, height == Self.PAGE ? Theme.SPACE.l : Theme.SPACE.m)
        .frame(height: height)
        .background(Theme.raised, in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous).strokeBorder(focused ? Theme.accent : height == Self.PAGE ? Theme.lineStrong : .clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture { focused = true } //A click anywhere in the box counts, not only on the text
    }
}

extension View
{
    //strong is for the model bar and the focused composer
    func fieldBox(focused: Bool, strong: Bool = false, invalid: Bool = false, height: CGFloat? = nil,
                  padding: CGFloat = Theme.SPACE.m, radius: CGFloat = Theme.RADIUS) -> some View
    {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let border = invalid ? Theme.bad : (focused ? Theme.accent : (strong ? Theme.lineStrong : Theme.line))
        return self
            .padding(.horizontal, padding)
            .padding(.vertical, height == nil ? padding : 0)
            .frame(height: height)
            .background(Theme.raised, in: shape)
            .overlay(shape.strokeBorder(border, lineWidth: 1))
    }
}

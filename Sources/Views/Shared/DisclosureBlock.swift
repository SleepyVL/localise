import SwiftUI

//Pass isOpen to keep the open state yourself

struct DisclosureBlock<Header: View, Content: View>: View
{
    var isOpen: Binding<Bool>? = nil
    var startsOpen = false
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content
    @State private var localOpen: Bool? = nil
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var open: Bool { isOpen?.wrappedValue ?? localOpen ?? startsOpen }

    var body: some View
    {
        let shape = RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous)
        VStack(alignment: .leading, spacing: 0)
        {
            Button
            {
                if let isOpen { isOpen.wrappedValue.toggle() }
                else { localOpen = !open }
            }
            label:
            {
                HStack(spacing: Theme.PART_GAP)
                {
                    Image(systemName: "chevron.right")
                        .font(.system(size: Theme.ICON.small, weight: .medium))
                        .foregroundStyle(Theme.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .animation(reduceMotion ? nil : Theme.QUICK, value: open)
                    header
                }
                .lineLimit(1)
                .padding(.horizontal, Theme.SPACE.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: Theme.CONTROL)
                .background(hovering ? Theme.hover : .clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityValue(open ? "Open" : "Closed")
            if open
            {
                FadeIn
                {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, Theme.CONTROL_INSET)
                        .padding(.bottom, Theme.SPACE.m)
                        .padding(.top, Theme.SPACE.xxs)
                }
            }
        }
        .background(Theme.sidebar, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Theme.line, lineWidth: 1))
    }
}

struct FadeIn<Content: View>: View
{
    @ViewBuilder var content: Content
    @State private var shown = false

    var body: some View
    {
        content
            .opacity(shown ? 1 : 0)
            .onAppear { withAnimation(Theme.QUICK) { shown = true } }
    }
}

import SwiftUI

struct NoticeStrip<Actions: View>: View
{
    var text: String
    var colour: Color = Theme.bad
    var symbol = "exclamationmark.octagon.fill"
    var block = false
    @ViewBuilder var actions: Actions

    var body: some View
    {
        if block
        {
            HStack(spacing: Theme.SPACE.m)
            {
                icon
                words
                actions
            }
                .padding(.horizontal, Theme.CONTROL_INSET)
                .padding(.vertical, 7)
                .background(Theme.tint(colour), in: RoundedRectangle(cornerRadius: Theme.RADIUS, style: .continuous))
        }
        else
        {
            //Buttons go under the words when they do not fit beside them
            ViewThatFits(in: .horizontal)
            {
                HStack(spacing: Theme.SPACE.m)
                {
                    icon
                    words.lineLimit(1)
                    actions
                }
                HStack(alignment: .firstTextBaseline, spacing: Theme.SPACE.m)
                {
                    icon
                    VStack(alignment: .leading, spacing: Theme.SPACE.s)
                    {
                        words.fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: Theme.SPACE.m) { actions }
                    }
                }
            }
                .padding(.horizontal, Theme.SPACE.l)
                .padding(.vertical, Theme.SPACE.s)
                .background(Theme.tint(colour))
                .background(Theme.window)
                .overlay(alignment: .bottom) { Hairline() }
        }
    }

    private var icon: some View { Image(systemName: symbol).font(.system(size: block ? Theme.ICON.inline : Theme.ICON.row)).foregroundStyle(colour) }

    private var words: some View
    {
        Text(text).font(Theme.label).foregroundStyle(Theme.text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension NoticeStrip where Actions == EmptyView
{
    init(text: String, colour: Color = Theme.bad, symbol: String = "exclamationmark.octagon.fill", block: Bool = false)
    {
        self.init(text: text, colour: colour, symbol: symbol, block: block) { EmptyView() }
    }
}

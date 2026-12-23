import SwiftUI

struct PaneHeader<Actions: View>: View
{
    var title: String
    var prefix: String? = nil
    var subtitle: String? = nil
    @ViewBuilder var actions: Actions

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            VStack(alignment: .leading, spacing: Theme.SPACE.xxs)
            {
                HStack(spacing: 0)
                {
                    if let prefix
                    {
                        Text(prefix).font(.system(size: 15)).kerning(Theme.TITLE_KERNING).foregroundStyle(Theme.tertiary)
                    }
                    Text(title).titleText().foregroundStyle(Theme.text)
                }
                .lineLimit(1)
                .truncationMode(.middle)
                if let subtitle
                {
                    Text(subtitle).font(Theme.caption).foregroundStyle(Theme.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: Theme.SPACE.m)
            actions
        }
        .padding(.horizontal, Theme.SPACE.xl)
        .frame(height: Theme.PANE_HEADER)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

extension PaneHeader where Actions == EmptyView
{
    init(title: String, prefix: String? = nil, subtitle: String? = nil)
    {
        self.init(title: title, prefix: prefix, subtitle: subtitle) { EmptyView() }
    }
}

struct SubHeader<Leading: View, Trailing: View>: View
{
    var inset: CGFloat = Theme.SPACE.xl //8 above a list in a side pane
    var divided = true
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            leading
            Spacer(minLength: Theme.SPACE.m)
            trailing
        }
        .padding(.horizontal, inset)
        .frame(height: Theme.SUB_HEADER)
        .overlay(alignment: .bottom) { if divided { Hairline() } }
    }
}

extension SubHeader where Trailing == EmptyView
{
    init(inset: CGFloat = Theme.SPACE.xl, divided: Bool = true, @ViewBuilder leading: () -> Leading)
    {
        self.init(inset: inset, divided: divided, leading: leading) { EmptyView() }
    }
}

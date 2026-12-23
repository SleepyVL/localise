import SwiftUI

struct SectionTitle: View
{
    var text: String

    var body: some View
    {
        Text(text)
            .microText()
            .foregroundStyle(Theme.tertiary)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SectionHeader<Trailing: View>: View
{
    var title: String
    var divided = true
    @ViewBuilder var trailing: Trailing

    var body: some View
    {
        VStack(spacing: 0)
        {
            if divided { Hairline().padding(.top, 10) }
            HStack(alignment: .lastTextBaseline, spacing: Theme.SPACE.m)
            {
                SectionTitle(text: title)
                trailing.font(Theme.caption)
            }
            .padding(.bottom, Theme.SPACE.s)
            .frame(height: Theme.ROW, alignment: .bottom)
        }
    }
}

extension SectionHeader where Trailing == EmptyView
{
    init(title: String, divided: Bool = true)
    {
        self.init(title: title, divided: divided) { EmptyView() }
    }
}

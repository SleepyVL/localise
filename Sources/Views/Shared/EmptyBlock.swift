import SwiftUI

struct EmptyBlock<Actions: View, Facts: View>: View
{
    enum Placement
    {
        case column //520 wide and centred, for the transcript
        case corner //Top left, for a list or detail pane
    }

    static var COLUMN_WIDTH: CGFloat { 520 }
    static var COLUMN_TOP: CGFloat { 96 }
    static var CORNER_INSET: CGFloat { 20 }

    var title: String
    var detail: String? = nil
    var mark = false
    var symbol: String? = nil
    var placement: Placement = .column
    @ViewBuilder var actions: Actions
    @ViewBuilder var facts: Facts

    var body: some View
    {
        let block = VStack(alignment: .leading, spacing: Theme.SPACE.m)
        {
            if mark { LocaliseMark().frame(width: 28, height: 28).padding(.bottom, Theme.SPACE.xs) }
            if let symbol
            {
                Image(systemName: symbol).font(.system(size: Theme.ICON.empty)).foregroundStyle(Theme.tertiary).padding(.bottom, Theme.SPACE.xxs)
            }
            if placement == .column { Text(title).titleText().foregroundStyle(Theme.text) }
            else { Text(title).font(Theme.heading).foregroundStyle(Theme.text) }
            if let detail
            {
                Text(detail).font(Theme.body).lineSpacing(2).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: Theme.SPACE.m) { actions }.padding(.top, Theme.SPACE.xs)
            VStack(alignment: .leading, spacing: 0) { facts }.padding(.top, Theme.SPACE.xl)
        }
        switch placement
        {
        case .column:
            block
                .frame(maxWidth: Self.COLUMN_WIDTH, alignment: .leading)
                .padding(.top, Self.COLUMN_TOP)
                .padding(.horizontal, Theme.SPACE.xxl)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        case .corner:
            block
                .frame(maxWidth: Self.COLUMN_WIDTH, alignment: .leading)
                .padding(Self.CORNER_INSET)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}

extension EmptyBlock where Facts == EmptyView
{
    init(title: String, detail: String? = nil, mark: Bool = false, symbol: String? = nil, placement: Placement = .column,
         @ViewBuilder actions: () -> Actions)
    {
        self.init(title: title, detail: detail, mark: mark, symbol: symbol, placement: placement, actions: actions) { EmptyView() }
    }
}

extension EmptyBlock where Actions == EmptyView, Facts == EmptyView
{
    init(title: String, detail: String? = nil, mark: Bool = false, symbol: String? = nil, placement: Placement = .column)
    {
        self.init(title: title, detail: detail, mark: mark, symbol: symbol, placement: placement) { EmptyView() } facts: { EmptyView() }
    }
}

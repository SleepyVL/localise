import SwiftUI

//A column's width includes the 8 pt each cell keeps on both sides

struct DataColumn
{
    enum Width
    {
        case fill(min: CGFloat)
        case fixed(CGFloat)
    }

    var title: String
    var width: Width
    var trailing: Bool

    init(_ title: String, _ width: Width, trailing: Bool = false)
    {
        self.title = title
        self.width = width
        self.trailing = trailing
    }
}

struct DataCell<Content: View>: View
{
    var column: DataColumn
    var content: Content

    init(_ column: DataColumn, @ViewBuilder content: () -> Content)
    {
        self.column = column
        self.content = content()
    }

    var body: some View
    {
        let alignment: Alignment = column.trailing ? .trailing : .leading
        let cell = HStack(spacing: Theme.SPACE.m) { content }.lineLimit(1).padding(.horizontal, Theme.SPACE.m)
        switch column.width
        {
        case .fill(let minimum): cell.frame(minWidth: minimum, maxWidth: .infinity, alignment: alignment)
        case .fixed(let width): cell.frame(width: width, alignment: alignment)
        }
    }
}

struct DataTableHeader: View
{
    var columns: [DataColumn]

    var body: some View
    {
        HStack(spacing: 0)
        {
            ForEach(columns.indices, id: \.self)
            { index in
                DataCell(columns[index]) { Text(columns[index].title).microText().foregroundStyle(Theme.tertiary) }
            }
        }
        .padding(.horizontal, Theme.SPACE.m)
        .frame(height: Theme.TABLE_HEADER)
        .overlay(alignment: .bottom) { Hairline() }
    }
}

struct DataTableRow<Content: View>: View
{
    var tall = false
    var forced: ControlState? = nil
    @ViewBuilder var content: Content
    @State private var hovering = false

    var body: some View
    {
        let hovered = forced == .hover || (forced == nil && hovering)
        HStack(spacing: 0) { content }
            .environment(\.rowState, RowState(hovered: hovered, selected: false))
            .padding(.horizontal, Theme.SPACE.m)
            .frame(height: tall ? Theme.ROW_TALL : Theme.TABLE_ROW)
            .background(hovered ? Theme.hover : .clear)
            .overlay(alignment: .bottom) { Hairline() }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}

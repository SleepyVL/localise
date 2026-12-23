import SwiftUI

struct KeyValueRow<Value: View>: View
{
    var label: String
    var labelWidth: CGFloat? = nil
    var strong = false
    var height: CGFloat = Theme.CONTROL
    @ViewBuilder var value: Value

    var body: some View
    {
        HStack(spacing: Theme.SPACE.m)
        {
            Text(label)
                .font(labelWidth == nil ? Theme.label : Theme.caption)
                .foregroundStyle(strong ? Theme.text : Theme.secondary)
                .lineLimit(1)
                .frame(width: labelWidth, alignment: .leading)
            if labelWidth == nil { Spacer(minLength: Theme.SPACE.m) }
            value
            if labelWidth != nil { Spacer(minLength: 0) }
        }
        .frame(height: height)
    }
}

extension KeyValueRow where Value == Text
{
    init(label: String, value: String, labelWidth: CGFloat? = nil, strong: Bool = false, valueColour: Color = Theme.text)
    {
        self.label = label
        self.labelWidth = labelWidth
        self.strong = strong
        self.height = Theme.VALUE_ROW
        self.value = Text(value).font(Theme.figure).foregroundColor(valueColour)
    }
}

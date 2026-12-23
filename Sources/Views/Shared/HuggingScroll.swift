import SwiftUI

//A ScrollView takes all the room it can, this one only takes what its content needs

struct HuggingScroll<Content: View>: View
{
    var maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 0

    var body: some View
    {
        ScrollView
        {
            content.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(height: min(maxHeight, max(1, contentHeight)))
    }
}

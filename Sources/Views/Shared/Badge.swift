import SwiftUI

//A status word on a chip. Rows and tables use StatusWord, which has no chip

struct Badge: View
{
    var text: String
    var colour: Color

    var body: some View
    {
        HStack(spacing: 5)
        {
            Circle().fill(colour).frame(width: 5, height: 5)
            Text(text).font(Theme.captionStrong).foregroundStyle(colour).lineLimit(1)
        }
        .padding(.horizontal, Theme.SPACE.s)
        .frame(height: Theme.BADGE)
        .background(Theme.tint(colour), in: RoundedRectangle(cornerRadius: Theme.RADIUS_SMALL, style: .continuous))
        .animation(Theme.FADE, value: colour)
    }
}

import SwiftUI

struct Hairline: View
{
    var vertical = false

    var body: some View
    {
        Rectangle()
            .fill(Theme.line)
            .frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

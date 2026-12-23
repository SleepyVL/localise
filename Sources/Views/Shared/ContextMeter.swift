import SwiftUI

struct ContextMeter: View
{
    var used: Int
    var limit: Int

    private var fraction: Double { limit > 0 ? Double(used) / Double(limit) : 0 }

    private var colour: Color
    {
        if fraction >= 0.95 { return Theme.bad }
        return fraction >= 0.8 ? Theme.warn : Theme.secondary
    }

    var body: some View
    {
        HStack(spacing: Theme.SPACE.s)
        {
            Text("\(Figures.count(used)) of \(Figures.count(limit)) ctx").font(Theme.figure).foregroundStyle(Theme.tertiary).lineLimit(1)
            ProgressLine(fraction: fraction, colour: colour).frame(width: 40)
        }
        .help("Tokens used by this chat, of the context the model was loaded with")
        .accessibilityElement()
        .accessibilityLabel("\(Figures.count(used)) of \(Figures.count(limit)) context tokens used")
    }
}

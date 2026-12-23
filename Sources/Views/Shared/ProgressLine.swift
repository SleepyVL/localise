import SwiftUI

struct ProgressLine: View
{
    var fraction: Double
    var colour: Color = Theme.accent
    var height: CGFloat = 3

    var body: some View
    {
        GeometryReader
        { geometry in
            ZStack(alignment: .leading)
            {
                Capsule().fill(Theme.line)
                Capsule().fill(colour).frame(width: max(0, min(1, fraction)) * geometry.size.width)
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityValue("\(Int((max(0, min(1, fraction)) * 100).rounded())) per cent")
    }
}

//For work with no known progress. It stays still under Reduce Motion
struct BusyLine: View
{
    var colour: Color = Theme.accent
    var height: CGFloat = 3
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View
    {
        TimelineView(.animation(paused: reduceMotion || Theme.stillOverride))
        { context in
            GeometryReader
            { geometry in
                //Crosses the bar once every 1.4 seconds
                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                let width = geometry.size.width * 0.3
                ZStack(alignment: .leading)
                {
                    Capsule().fill(Theme.line)
                    if reduceMotion || Theme.stillOverride { Capsule().fill(colour.opacity(0.4)) }
                    else { Capsule().fill(colour).frame(width: width).offset(x: (geometry.size.width + width) * phase - width) }
                }
                .clipShape(Capsule())
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

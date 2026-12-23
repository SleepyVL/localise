import SwiftUI

//The word always says the state too, so colour is never the only cue

struct StatusDot: View
{
    var colour: Color
    var ring = false
    var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var still: Bool { reduceMotion || Theme.stillOverride }

    var body: some View
    {
        //Fades between 100% and 40%, 0.8 seconds each way
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !pulsing || still))
        { context in
            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
            dot.opacity(pulsing && !still ? 0.7 + 0.3 * cos(phase * 2 * .pi) : 1)
        }
        .frame(width: Theme.DOT, height: Theme.DOT)
        .animation(Theme.FADE, value: colour)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var dot: some View
    {
        if ring { Circle().strokeBorder(colour, lineWidth: 1.5) }
        else { Circle().fill(colour) }
    }
}

struct StatusWord: View
{
    var text: String
    var colour: Color
    var dot = false
    var busy = false

    var body: some View
    {
        HStack(spacing: 5)
        {
            if busy { ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 10, height: 10) }
            if dot { StatusDot(colour: colour) }
            Text(text).font(Theme.caption).foregroundStyle(colour).lineLimit(1)
        }
        .animation(Theme.FADE, value: colour)
    }
}

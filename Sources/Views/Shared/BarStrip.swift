import SwiftUI

//The thin strip under the model bar: loading progress, then memory in use

struct BarStrip: View
{
    enum Mode: Equatable
    {
        case none
        case progress(Double)
        case busy
        case level(Double, expected: Bool = false) //expected means a full bar was planned, so it is not a warning
    }

    static let HEIGHT: CGFloat = 2

    var mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View
    {
        GeometryReader
        { geometry in
            switch mode
            {
            case .none:
                Color.clear
            case .progress(let fraction):
                Rectangle()
                    .fill(Theme.accent)
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
                    .animation(.linear(duration: 0.2), value: fraction)
            case .level(let fraction, let expected):
                Rectangle()
                    .fill(Theme.colour(forLevel: fraction, expected: expected).opacity(0.7))
                    .frame(width: max(0, min(1, fraction)) * geometry.size.width)
            case .busy:
                if reduceMotion || Theme.stillOverride { Rectangle().fill(Theme.accent.opacity(0.4)) }
                else
                {
                    TimelineView(.animation)
                    { context in
                        //A piece 30% wide crosses once every 1.4 seconds
                        let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
                        let width = geometry.size.width * 0.3
                        Rectangle().fill(Theme.accent).frame(width: width).offset(x: (geometry.size.width + width) * phase - width)
                    }
                }
            }
        }
        .frame(height: Self.HEIGHT)
        .clipped()
        .accessibilityHidden(true)
    }
}

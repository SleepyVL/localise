import SwiftUI

//A line of the generation speed, newest on the right. Never animated, so it is safe under Reduce Motion

struct PulseTrace: View
{
    static let WIDTH: CGFloat = 96
    static let HEIGHT: CGFloat = 12
    static let SAMPLES = 48

    var samples: [Double]

    var body: some View
    {
        Canvas
        { context, size in
            let floor = size.height - 0.5
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: floor))
            baseline.addLine(to: CGPoint(x: size.width, y: floor))
            context.stroke(baseline, with: .color(Theme.line), lineWidth: 1)

            let points = Self.points(samples, in: size)
            guard points.count > 1 else { return }
            var trace = Path()
            trace.addLines(points)
            context.stroke(trace, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
        }
        .frame(width: Self.WIDTH, height: Self.HEIGHT)
        .accessibilityHidden(true) //The figure beside it says the speed
    }

    //Empty while every sample is zero
    static func points(_ samples: [Double], in size: CGSize) -> [CGPoint]
    {
        let recent = Array(samples.suffix(SAMPLES))
        guard let peak = recent.max(), peak > 0 else { return [] }
        let step = size.width / CGFloat(SAMPLES - 1)
        let floor = size.height - 0.5
        let top: CGFloat = 0.5
        return recent.enumerated().map
        { index, value in
            let x = size.width - CGFloat(recent.count - 1 - index) * step
            let y = floor - CGFloat(max(0, value) / peak) * (floor - top)
            return CGPoint(x: x, y: y)
        }
    }
}

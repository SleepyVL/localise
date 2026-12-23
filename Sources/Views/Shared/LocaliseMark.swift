import SwiftUI

//The house from the app icon, drawn on a 72 by 70 grid
struct LocaliseMark: View
{
    private static func rounded(_ corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)]) -> Path
    {
        var path = Path()
        let last = corners[corners.count - 1]
        path.move(to: CGPoint(x: (last.x + corners[0].x) / 2, y: (last.y + corners[0].y) / 2))
        for (index, corner) in corners.enumerated()
        {
            let next = corners[(index + 1) % corners.count]
            path.addArc(tangent1End: CGPoint(x: corner.x, y: corner.y), tangent2End: CGPoint(x: next.x, y: next.y), radius: corner.radius)
        }
        path.closeSubpath()
        return path
    }

    var body: some View
    {
        Canvas
        { context, size in
            let unit = min(size.width / 72, size.height / 70)
            context.translateBy(x: (size.width - 72 * unit) / 2, y: (size.height - 70 * unit) / 2)
            context.scaleBy(x: unit, y: unit)
            context.fill(Path(roundedRect: CGRect(x: 50.5, y: 5.5, width: 8.5, height: 19), cornerRadius: 2.2), with: .color(Theme.accentPressed))
            context.fill(Self.rounded([(36, 4.5, 4), (62, 27.5, 3), (62, 57.5, 8), (32, 57.5, 2.5), (18, 69.5, 2.4), (18, 57.5, 0.6), (10, 57.5, 7.9), (10, 27.5, 3)]),
                         with: .color(Theme.lineStrong))
            for x in [23.5, 36, 48.5] as [CGFloat]
            {
                context.fill(Path(ellipseIn: CGRect(x: x - 3.7, y: 36.1, width: 7.4, height: 7.4)), with: .color(Theme.labelBlue))
            }
            var roof = Path()
            roof.move(to: CGPoint(x: 4.5, y: 30.5))
            roof.addArc(tangent1End: CGPoint(x: 36, y: 3.1), tangent2End: CGPoint(x: 67.5, y: 30.5), radius: 5)
            roof.addLine(to: CGPoint(x: 67.5, y: 30.5))
            context.stroke(roof, with: .color(Theme.accent), style: StrokeStyle(lineWidth: 8.6, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}

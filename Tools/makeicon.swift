import AppKit

//Draws the app icon in every size. build.sh runs this and turns the folder into AppIcon.icns

let arguments = CommandLine.arguments
guard arguments.count > 1 else
{
    print("Usage: swift Tools/makeicon.swift <iconset folder>")
    exit(1)
}
let folder = URL(fileURLWithPath: arguments[1])
try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

func colour(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor
{
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func rounded(_ corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)]) -> NSBezierPath
{
    let path = NSBezierPath()
    let last = corners[corners.count - 1]
    path.move(to: NSPoint(x: (last.x + corners[0].x) / 2, y: (last.y + corners[0].y) / 2))
    for (index, corner) in corners.enumerated()
    {
        let next = corners[(index + 1) % corners.count]
        path.appendArc(from: NSPoint(x: corner.x, y: corner.y), to: NSPoint(x: next.x, y: next.y), radius: corner.radius)
    }
    path.close()
    return path
}

func draw(pixels: Int) -> Data?
{
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                        samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    let size = CGFloat(pixels)

    //Inset the way macOS icons are
    let inset = size * 0.1
    let tile = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
    let shape = NSBezierPath(roundedRect: tile, xRadius: tile.width * 0.225, yRadius: tile.width * 0.225)
    NSGradient(starting: colour(0x2E2E31), ending: colour(0x161618))?.draw(in: shape, angle: -90)

    //Drawn on a grid of 100. LocaliseMark.swift has the same shape without the tile
    let unit = tile.width / 100
    var grid = AffineTransform.identity
    grid.translate(x: tile.minX, y: tile.minY)
    grid.scale(unit)
    func fill(_ path: NSBezierPath, _ top: UInt32, _ bottom: UInt32, shadow: (alpha: CGFloat, blur: CGFloat, drop: CGFloat)? = nil)
    {
        path.transform(using: grid)
        if let shadow
        {
            NSGraphicsContext.saveGraphicsState()
            let soft = NSShadow()
            soft.shadowColor = NSColor(white: 0, alpha: shadow.alpha)
            soft.shadowBlurRadius = shadow.blur * unit
            soft.shadowOffset = NSSize(width: 0, height: -shadow.drop * unit)
            soft.set()
            colour(bottom).setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
        }
        NSGradient(starting: colour(top), ending: colour(bottom))?.draw(in: path, angle: -90)
    }

    fill(NSBezierPath(roundedRect: NSRect(x: 64.5, y: 60, width: 8.5, height: 19), xRadius: 2.2, yRadius: 2.2), 0x456FB5, 0x355C9F)
    fill(rounded([(50, 80, 4), (76, 57, 3), (76, 27, 8), (46, 27, 2.5), (32, 15, 2.4), (32, 27, 0.6), (24, 27, 7.9), (24, 57, 3)]), 0x595C64, 0x43454C, shadow: (0.28, 7, 3))
    for x in [37.5, 50, 62.5] as [CGFloat]
    {
        fill(NSBezierPath(ovalIn: NSRect(x: x - 3.7, y: 41, width: 7.4, height: 7.4)), 0x9DBDF0, 0x7DA5E6)
    }
    let line = CGMutablePath()
    line.move(to: CGPoint(x: 18.5, y: 54))
    line.addArc(tangent1End: CGPoint(x: 50, y: 81.4), tangent2End: CGPoint(x: 81.5, y: 54), radius: 5)
    line.addLine(to: CGPoint(x: 81.5, y: 54))
    fill(NSBezierPath(cgPath: line.copy(strokingWithWidth: 8.6, lineCap: .round, lineJoin: .round, miterLimit: 10)), 0x6A97DD, 0x3F6FC2, shadow: (0.22, 3, 1.6))

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])
}

//The names and sizes iconutil expects
let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024)
]
for entry in sizes
{
    guard let data = draw(pixels: entry.pixels) else
    {
        print("Could not draw \(entry.name)")
        exit(1)
    }
    try data.write(to: folder.appendingPathComponent("\(entry.name).png"))
}
print("Wrote \(sizes.count) icon pictures to \(folder.path)")

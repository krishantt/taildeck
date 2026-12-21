import AppKit

// Draw at each pixel size so the status mark stays sharp in Finder and Spotlight.
let folder = URL(fileURLWithPath: "build/TailDeck.iconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
  for scale in 1...2 {
    let n = size * scale
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n, bitsPerSample: 8, samplesPerPixel: 4,
      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(n) / 1024, y: CGFloat(n) / 1024)
    let tile = NSBezierPath(
      roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832), xRadius: 190, yRadius: 190)
    ctx.saveGState()
    ctx.setShadow(
      offset: CGSize(width: 0, height: -CGFloat(n) * 0.018), blur: CGFloat(n) * 0.034,
      color: NSColor.black.withAlphaComponent(0.34).cgColor)
    NSColor.black.setFill()
    tile.fill()
    ctx.restoreGState()
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
      NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: 1)
    }
    NSGradient(starting: color(4, 4, 4), ending: color(42, 42, 42))!.draw(in: tile, angle: 78)
    tile.lineWidth = 4
    NSColor.white.withAlphaComponent(0.18).setStroke()
    tile.stroke()
    let white = NSColor.white
    let triangle = NSBezierPath()
    triangle.move(to: NSPoint(x: 302, y: 302))
    triangle.line(to: NSPoint(x: 512, y: 722))
    triangle.line(to: NSPoint(x: 722, y: 302))
    triangle.close()
    triangle.lineJoinStyle = .round
    triangle.lineWidth = 51
    white.setStroke()
    triangle.stroke()
    for x in 0...2 {
      for y in 0...2 {
        let live = (y == 0 && x != 1) || (y == 2 && x == 1)
        let r: CGFloat = live ? 83 : 33
        let dot = NSBezierPath(
          ovalIn: NSRect(
            x: CGFloat(302 + 210 * x) - r, y: CGFloat(302 + 210 * y) - r, width: r * 2,
            height: r * 2))
        (live ? white : color(185, 185, 185)).setFill()
        if y != 0 || live { dot.fill() }
      }
    }
    NSGraphicsContext.restoreGraphicsState()
    let png = rep.representation(using: .png, properties: [:])!
    let name = "icon_\(size)x\(size)" + (scale == 2 ? "@2x" : "") + ".png"
    try png.write(to: folder.appendingPathComponent(name))
    if n == 256 { try png.write(to: URL(fileURLWithPath: "assets/TailDeck.png")) }
  }
}

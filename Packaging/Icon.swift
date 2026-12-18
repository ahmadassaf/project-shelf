import AppKit

// The shelf mark uses the same teal and file-tab shapes as the library window.
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor {
  NSColor(srgbRed: r, green: g, blue: b, alpha: 1)
}
for side in [16, 32, 128, 256, 512] {
  for scale in 1...2 {
    let px = side * scale
    let rep = NSBitmapImageRep(
      bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let transform = NSAffineTransform()
    transform.scale(by: CGFloat(px) / 128)
    transform.concat()
    let tile = NSBezierPath(
      roundedRect: NSRect(x: 8, y: 8, width: 112, height: 112), xRadius: 25, yRadius: 25)
    NSGradient(starting: color(0.08, 0.39, 0.37), ending: color(0.035, 0.20, 0.23))!.draw(
      in: tile, angle: -80)
    func rounded(
      _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ radius: CGFloat, _ fill: NSColor
    ) {
      fill.setFill()
      NSBezierPath(
        roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: radius, yRadius: radius
      ).fill()
    }
    rounded(27, 48, 69, 40, 5, color(0.43, 0.76, 0.68))
    rounded(27, 76, 27, 16, 5, color(0.43, 0.76, 0.68))
    rounded(33, 43, 66, 38, 5, color(0.69, 0.87, 0.77))
    rounded(37, 38, 64, 35, 5, color(0.95, 0.94, 0.80))
    rounded(44, 62, 17, 3, 1.4, color(0.26, 0.48, 0.43))
    rounded(24, 29, 80, 5, 2.4, color(0.61, 0.80, 0.69))
    NSGraphicsContext.restoreGraphicsState()
    let suffix = scale == 2 ? "@2x" : ""
    let name = "icon_\(side)x\(side)\(suffix).png"
    try rep.representation(using: .png, properties: [:])!.write(
      to: output.appendingPathComponent(name))
  }
}

// Draws the app icon at every size macOS needs: swift icon.swift <out.iconset>
import Cocoa

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(pixels) / 1024

    let tile = NSBezierPath(roundedRect: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s),
                            xRadius: 185 * s, yRadius: 185 * s)
    NSGradient(starting: NSColor(red: 0.00, green: 0.36, blue: 0.85, alpha: 1),
               ending: NSColor(red: 0.20, green: 0.66, blue: 1.00, alpha: 1))!.draw(in: tile, angle: 90)

    NSColor.white.setStroke()
    let phone = NSBezierPath(roundedRect: NSRect(x: 342 * s, y: 232 * s, width: 340 * s, height: 560 * s),
                             xRadius: 60 * s, yRadius: 60 * s)
    phone.lineWidth = 40 * s
    phone.stroke()

    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: 512 * s, y: 660 * s))
    arrow.line(to: NSPoint(x: 512 * s, y: 380 * s))
    arrow.move(to: NSPoint(x: 422 * s, y: 470 * s))
    arrow.line(to: NSPoint(x: 512 * s, y: 380 * s))
    arrow.line(to: NSPoint(x: 602 * s, y: 470 * s))
    arrow.lineWidth = 46 * s
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.stroke()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}

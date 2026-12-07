// Draws the app icon and writes Resources/AppIcon.icns.   Run:  swift Tools/make-icon.swift
import AppKit

func draw(_ ctx: CGContext) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(colorSpace: space, components: [r, g, b, a])!
    }
    // The standard macOS shape: an 824 pt rounded square on a 1024 pt canvas.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: body, cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0, 0, 0, 0.35))
    ctx.addPath(shape)
    ctx.setFillColor(color(0.07, 0.07, 0.08))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: space, colors: [color(0.19, 0.19, 0.22), color(0.055, 0.055, 0.065)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.minY), options: [])
    ctx.restoreGState()
    ctx.addPath(CGPath(roundedRect: body.insetBy(dx: 3, dy: 3), cornerWidth: 183, cornerHeight: 183, transform: nil))
    ctx.setStrokeColor(color(1, 1, 1, 0.10))
    ctx.setLineWidth(6)
    ctx.strokePath()

    // Three lines of "words": said (dim), the line being read with the current word lit, still to come.
    func bar(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ fill: CGColor, height: CGFloat = 58) {
        ctx.addPath(CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
                           cornerWidth: height / 2, cornerHeight: height / 2, transform: nil))
        ctx.setFillColor(fill)
        ctx.fillPath()
    }
    func row(_ y: CGFloat, _ widths: [CGFloat], _ fill: CGColor, from start: CGFloat = 196) {
        var x = start
        for width in widths {
            bar(x, y, width, fill)
            x += width + 30
        }
    }
    row(676, [150, 110, 200, 82], color(1, 1, 1, 0.20))
    let yellow = color(1.0, 0.80, 0.26)
    ctx.addPath(CGPath(roundedRect: CGRect(x: 176, y: 500, width: 216, height: 98), cornerWidth: 34, cornerHeight: 34, transform: nil))
    ctx.setFillColor(color(1.0, 0.80, 0.26, 0.24))
    ctx.fillPath()
    bar(196, 520, 176, yellow)
    row(520, [132, 190], color(1, 1, 1, 0.96), from: 196 + 176 + 30)
    row(364, [190, 124, 150], color(1, 1, 1, 0.50))

    // The record light.
    let dot = CGRect(x: 690, y: 190, width: 128, height: 128)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 34, color: color(1.0, 0.23, 0.19, 0.55))
    ctx.setFillColor(color(1.0, 0.23, 0.19))
    ctx.fillEllipse(in: dot)
    ctx.restoreGState()
}

func render(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    ctx.interpolationQuality = .high
    ctx.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw(ctx)
    return rep.representation(using: .png, properties: [:])!
}

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconset = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for (points, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try render(points * scale).write(to: iconset.appendingPathComponent(name))
}
try FileManager.default.createDirectory(at: root.appendingPathComponent("Resources"), withIntermediateDirectories: true)
let task = Process()
task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
task.arguments = ["-c", "icns", iconset.path, "-o", root.appendingPathComponent("Resources/AppIcon.icns").path]
try task.run()
task.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
print(task.terminationStatus == 0 ? "Wrote Resources/AppIcon.icns" : "iconutil failed")

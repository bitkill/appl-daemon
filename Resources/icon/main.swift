// Regenerates Resources/AppIcon.icns. From the package root:
//   swiftc Sources/appl-daemon/Mark.swift Resources/icon/main.swift -o .build/make-icon
//   .build/make-icon .build/AppIcon.iconset
//   iconutil -c icns .build/AppIcon.iconset -o Resources/AppIcon.icns

import AppKit

func render(_ size: Int) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)

    // Standard macOS icon grid: 824pt tile centered on a 1024pt canvas.
    let tile = CGPath(
        roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
        cornerWidth: 186, cornerHeight: 186, transform: nil)
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -10 * CGFloat(size) / 1024), blur: 24 * CGFloat(size) / 1024,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.35))
    context.addPath(tile)
    context.setFillColor(CGColor(srgbRed: 0.1, green: 0.1, blue: 0.12, alpha: 1))
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    let colors = [
        CGColor(srgbRed: 0.25, green: 0.26, blue: 0.30, alpha: 1),
        CGColor(srgbRed: 0.07, green: 0.07, blue: 0.09, alpha: 1),
    ]
    context.drawLinearGradient(
        CGGradient(colorsSpace: space, colors: colors as CFArray, locations: nil)!,
        start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    context.restoreGState()

    Mark.draw(
        in: CGRect(x: 237, y: 245, width: 550, height: 550),
        color: CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1), context: context)

    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try render(points).write(to: output.appending(path: "icon_\(points)x\(points).png"))
    try render(points * 2).write(to: output.appending(path: "icon_\(points)x\(points)@2x.png"))
}

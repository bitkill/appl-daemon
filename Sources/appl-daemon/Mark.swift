// The appl-daemon mark: an apple with the MCP links cut out of it. Shared by
// the menu bar icon and the app icon generator (Resources/icon/main.swift).

#if canImport(AppKit)
import AppKit

enum Mark {
    /// Draws the mark in `color`, fitted to `rect` (y up).
    static func draw(in rect: CGRect, color: CGColor, context: CGContext) {
        context.saveGState()
        // Artwork space is 100 x 100, y down.
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: rect.width / 100, y: -rect.height / 100)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setFillColor(color)
        context.addPath(apple)
        context.addPath(leaf)
        context.fillPath()

        // MCP links, 180 x 180 in their own space.
        context.setBlendMode(.clear)
        context.translateBy(x: 24.5, y: 34)
        context.scaleBy(x: 0.285, y: 0.285)
        context.setLineWidth(15)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        context.addPath(links)
        context.strokePath()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    private static var apple: CGPath {
        let path = CGMutablePath()
        path.move(to: p(50, 29))
        path.addCurve(to: p(72, 23), control1: p(56, 26), control2: p(63, 23))
        path.addCurve(to: p(94, 52), control1: p(86, 23), control2: p(94, 35))
        path.addCurve(to: p(66, 97), control1: p(94, 74), control2: p(81, 97))
        path.addCurve(to: p(50, 94), control1: p(60, 97), control2: p(56, 94))
        path.addCurve(to: p(34, 97), control1: p(44, 94), control2: p(40, 97))
        path.addCurve(to: p(6, 52), control1: p(19, 97), control2: p(6, 74))
        path.addCurve(to: p(28, 23), control1: p(6, 35), control2: p(14, 23))
        path.addCurve(to: p(50, 29), control1: p(37, 23), control2: p(44, 26))
        path.closeSubpath()
        return path
    }

    private static var leaf: CGPath {
        let path = CGMutablePath()
        path.move(to: p(50, 22))
        path.addCurve(to: p(70, 2), control1: p(50, 10), control2: p(58, 2))
        path.addCurve(to: p(50, 22), control1: p(70, 14), control2: p(62, 22))
        path.closeSubpath()
        return path
    }

    private static var links: CGPath {
        let path = CGMutablePath()
        path.move(to: p(18, 84.85))
        path.addLine(to: p(85.88, 16.97))
        path.addCurve(to: p(119.82, 16.97), control1: p(95.25, 7.6), control2: p(110.45, 7.6))
        path.addCurve(to: p(119.82, 50.91), control1: p(129.2, 26.34), control2: p(129.2, 41.54))
        path.addLine(to: p(68.56, 102.18))
        path.move(to: p(69.27, 101.47))
        path.addLine(to: p(119.82, 50.91))
        path.addCurve(to: p(153.76, 50.91), control1: p(129.2, 41.54), control2: p(144.39, 41.54))
        path.addLine(to: p(154.12, 51.27))
        path.addCurve(to: p(154.12, 85.21), control1: p(163.49, 60.64), control2: p(163.49, 75.83))
        path.addLine(to: p(92.72, 146.6))
        path.addCurve(to: p(92.72, 157.91), control1: p(89.6, 149.72), control2: p(89.6, 154.79))
        path.addLine(to: p(105.33, 170.52))
        path.move(to: p(102.85, 33.94))
        path.addLine(to: p(52.65, 84.15))
        path.addCurve(to: p(52.65, 118.09), control1: p(43.28, 93.52), control2: p(43.28, 108.71))
        path.addCurve(to: p(86.59, 118.09), control1: p(62.02, 127.46), control2: p(77.22, 127.46))
        path.addLine(to: p(136.79, 67.88))
        return path
    }
}
#endif

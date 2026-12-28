import SwiftUI

/// Three agents' lines meeting at one point you watch.
/// The numbers match the drawing in Resources/icon.svg; change both together.
struct BrandMark: View {
    private static let box = CGRect(x: 190, y: 188, width: 648, height: 648)

    private static let strands: [Path] = [
        curve(332, CGPoint(x: 620, y: 445), 420), curve(512, CGPoint(x: 596, y: 512), 512), curve(692, CGPoint(x: 620, y: 579), 604),
    ]
    private static func curve(_ y: CGFloat, _ end: CGPoint, _ bend: CGFloat) -> Path {
        Path {
            $0.move(to: CGPoint(x: 244, y: y))
            $0.addCurve(to: end, control1: CGPoint(x: 420, y: y), control2: CGPoint(x: 470, y: bend))
        }
    }
    private static let starts = [332.0, 512, 692].map { Path(ellipseIn: CGRect(x: 198, y: $0 - 46, width: 92, height: 92)) }
    private static let ring = Path(ellipseIn: CGRect(x: 596, y: 408, width: 208, height: 208))

    var body: some View {
        Canvas { context, size in
            let scale = min(size.width, size.height) / Self.box.width
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -Self.box.minX, y: -Self.box.minY)
            for (i, color) in [Palette.blue, Palette.orange, Palette.aqua].enumerated() {
                context.stroke(Self.strands[i], with: .color(color), style: StrokeStyle(lineWidth: 56, lineCap: .round))
                context.fill(Self.starts[i], with: .color(color))
            }
            context.stroke(Self.ring, with: .color(.primary), lineWidth: 56)
        }
        .accessibilityHidden(true)
    }

    /// The ring fills in while an agent is working.
    static let menuBarIdle = glyph(working: false)
    static let menuBarWorking = glyph(working: true)

    private static func glyph(working: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
            guard let c = NSGraphicsContext.current?.cgContext else { return false }
            c.scaleBy(x: rect.width / box.width, y: rect.height / box.height)
            c.translateBy(x: -box.minX, y: -box.minY)
            c.setLineWidth(56)
            c.setLineCap(.round)
            for p in strands + [ring] { c.addPath(p.cgPath) }
            c.strokePath()
            for p in starts + (working ? [ring] : []) { c.addPath(p.cgPath) }
            c.fillPath()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = working ? "Agents working" : "No agent working"
        return image
    }
}

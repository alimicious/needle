import AppKit
import QuartzCore

/// The cog's angle, shared by the menu bar item and the pill so the icon never jumps when one hands
/// over to the other. It turns at a steady rate while running and holds still otherwise.
@MainActor
final class CogClock {
    /// Clockwise, one turn every six seconds (y points up, so a falling angle turns clockwise).
    static let rate = -2 * Double.pi / 6
    private var base: Double = 0
    private var since = CACurrentMediaTime()
    private(set) var running = false

    func setRunning(_ on: Bool) {
        guard on != running else { return }
        let now = CACurrentMediaTime()
        base = angle(at: now)
        since = now
        running = on
    }

    func angle(at time: CFTimeInterval = CACurrentMediaTime()) -> Double {
        running ? base + Self.rate * (time - since) : base
    }

    /// For renders: a fixed angle.
    func freeze(at angle: Double) {
        base = angle
        running = false
    }
}

/// Sizes, fonts and drawing shared by the menu bar item and the pill.
@MainActor
enum Ink {
    /// The status item's width: the system's square item (the menu bar's height), so the gaps
    /// either side of the cog match the icons around it.
    static let iconWidth: CGFloat = 22
    static let cogRadius: CGFloat = 8

    static let titleFont = rounded(NSFont.systemFont(ofSize: 13, weight: .medium))
    static let timeFont = rounded(NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold))

    private static func rounded(_ font: NSFont) -> NSFont {
        font.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: font.pointSize) } ?? font
    }

    static func textWidth(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    static func drawText(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, align: NSTextAlignment) {
        let style = NSMutableParagraphStyle()
        style.alignment = align
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        let height = ceil(font.ascender - font.descender)
        let textRect = NSRect(x: rect.minX, y: rect.midY - height / 2 - 0.5, width: rect.width, height: height)
        (text as NSString).draw(with: textRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes)
    }

    /// The icon: the chosen shape's outline (the cog unless changed in Settings) turned to `angle`,
    /// with play or pause upright inside it.
    static func drawCog(in rect: NSRect, angle: Double, playing: Bool, ink: NSColor, pressed: Bool, shape: IconShape = .cog) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if pressed {
            ink.withAlphaComponent(0.16).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)).fill()
        }
        ink.set()
        let outline = shape.path(center: center, rotation: angle)
        outline.lineWidth = 1.5
        outline.stroke()
        if playing {
            for dx in [-2.0, 2.0] {
                NSBezierPath(roundedRect: NSRect(x: center.x + dx - 1, y: center.y - 3.25, width: 2, height: 6.5), xRadius: 1, yRadius: 1).fill()
            }
        } else {
            let triangle = Glyph.play(center: NSPoint(x: center.x + 0.4, y: center.y), size: 6.5)
            triangle.lineWidth = 1
            triangle.fill()
            triangle.stroke()
        }
    }

    /// Solid white on a dark menu bar, solid black on a light one, like the system's own icons
    /// (labelColor would be a slightly see-through white).
    static func solid(_ appearance: NSAppearance) -> NSColor {
        isDark(appearance) ? .white : .black
    }

    static func isDark(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .vibrantLight, .vibrantDark])
        return match == .darkAqua || match == .vibrantDark
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "–:––" }
        let total = Int(max(seconds, 0).rounded(.down))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }
}

/// A view that draws with a closure and never takes clicks itself.
final class Canvas: NSView {
    var draw: (() -> Void)?
    override func draw(_ dirtyRect: NSRect) { draw?() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

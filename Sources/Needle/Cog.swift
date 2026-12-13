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

    // MARK: Eyes

    /// The pause marks read as a pair of eyes, so now and then they blink (sometimes twice) and
    /// glance aside. Random, but kept here so the item and the pill, drawing from the same clock,
    /// always blink together. Off with the setting, under Reduce Motion, and in renders.
    var lively = false {
        didSet { if lively && !oldValue { schedule(from: CACurrentMediaTime()) } }
    }
    private var frozenLook: Look?
    private var blinkStart: CFTimeInterval = -10
    private var blinkTwice = false
    private var nextBlink: CFTimeInterval = .infinity
    private var glanceStart: CFTimeInterval = -10
    private var glanceSide: CGFloat = 1
    private var nextGlance: CFTimeInterval = .infinity

    private static let blinkLength = 0.17, secondBlink = 0.24, glanceLength = 1.1

    private func schedule(from now: CFTimeInterval) {
        nextBlink = now + .random(in: 1.5...5)
        nextGlance = now + .random(in: 8...16)
    }

    /// Moves the schedule on to `time`, starting whatever was due.
    private func advance(to time: CFTimeInterval) {
        while time >= nextBlink {
            blinkStart = nextBlink
            blinkTwice = Int.random(in: 0..<5) == 0
            nextBlink = blinkStart + .random(in: 3.5...9)
        }
        while time >= nextGlance {
            glanceStart = nextGlance
            glanceSide = Bool.random() ? 1 : -1
            nextGlance = glanceStart + .random(in: 9...20)
        }
    }

    func look(at time: CFTimeInterval = CACurrentMediaTime()) -> Look {
        if let frozenLook { return frozenLook }
        guard lively else { return Look() }
        advance(to: time)
        var shut = Self.lid(time - blinkStart)
        if blinkTwice { shut = max(shut, Self.lid(time - blinkStart - Self.secondBlink)) }
        return Look(shut: shut, glance: glanceSide * Self.aside(time - glanceStart))
    }

    /// Whether the eyes are moving now (draw every frame) and, if not, when they next will.
    func eyesMoving(at time: CFTimeInterval) -> Bool {
        guard lively, frozenLook == nil else { return false }
        advance(to: time)
        let blinkEnd = blinkStart + Self.blinkLength + (blinkTwice ? Self.secondBlink : 0)
        return time < blinkEnd || time < glanceStart + Self.glanceLength
    }

    var nextEyeMovement: CFTimeInterval { min(nextBlink, nextGlance) }

    /// For renders: eyes held part-way.
    func freeze(look: Look) { frozenLook = look }

    /// A blink: shut fast, open a touch slower.
    private static func lid(_ t: Double) -> CGFloat {
        switch t {
        case ..<0: 0
        case ..<0.06: ease(t / 0.06)
        case ..<0.08: 1
        case ..<blinkLength: 1 - ease((t - 0.08) / (blinkLength - 0.08))
        default: 0
        }
    }

    /// A glance: over, a moment's look, and back.
    private static func aside(_ t: Double) -> CGFloat {
        switch t {
        case ..<0: 0
        case ..<0.15: ease(t / 0.15)
        case ..<0.85: 1
        case ..<glanceLength: 1 - ease((t - 0.85) / (glanceLength - 0.85))
        default: 0
        }
    }

    private static func ease(_ x: Double) -> CGFloat {
        let x = min(max(x, 0), 1)
        return CGFloat(x * x * (3 - 2 * x))
    }
}

/// Where the eyes are: how shut (0 open, 1 shut) and how far they've glanced (-1 left, 1 right).
struct Look: Equatable {
    var shut: CGFloat = 0
    var glance: CGFloat = 0
}

/// Sizes, fonts and drawing shared by the menu bar item and the pill.
@MainActor
enum Ink {
    /// The scrubber's round end, centred on the icon. Wider than the icon's slot in the menu bar
    /// (IconShape.slotWidth), so the scrubber reaches a little past the item's right edge.
    static let capWidth: CGFloat = 22
    static let cogRadius: CGFloat = 8
    nonisolated static let iconLineWidth: CGFloat = 1.5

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
    static func drawCog(in rect: NSRect, angle: Double, playing: Bool, ink: NSColor, pressed: Bool, shape: IconShape = .cog,
                        look: Look = Look()) {
        let center = NSPoint(x: rect.midX, y: rect.midY)
        if pressed {
            ink.withAlphaComponent(0.16).setFill()
            let size = min(20, rect.width + 1)  // inside the item, which clips anything past its edges
            NSBezierPath(ovalIn: NSRect(x: center.x - size / 2, y: center.y - size / 2, width: size, height: size)).fill()
        }
        ink.set()
        let outline = shape.path(center: center, rotation: angle)
        outline.lineWidth = iconLineWidth
        outline.stroke()
        if playing {
            // The pause marks, which double as eyes: shutting squeezes them to a short line.
            let height = 6.5 - 5.2 * look.shut, width = 2 + 0.6 * look.shut
            let shift = 1.2 * look.glance
            for dx in [-2.0, 2.0] {
                let bar = NSRect(x: center.x + dx + shift - width / 2, y: center.y - height / 2, width: width, height: height)
                NSBezierPath(roundedRect: bar, xRadius: 1, yRadius: min(1, height / 2)).fill()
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

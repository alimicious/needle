import AppKit

/// Paths shared by the menu bar glyph and the app icon.
enum Glyph {
    /// A Material cookie: a circle with soft scalloped lobes.
    static func cookie(center: CGPoint, radius: CGFloat, lobes: Int, depth: CGFloat, rotation: Double = 0) -> NSBezierPath {
        let path = NSBezierPath()
        let steps = 360
        for step in 0...steps {
            let theta = Double(step) / Double(steps) * 2 * .pi
            let r = radius * (1 - depth / 2 + depth / 2 * CGFloat(cos(Double(lobes) * (theta - rotation) + .pi / 2)))
            let point = CGPoint(x: center.x + r * CGFloat(cos(theta)), y: center.y + r * CGFloat(sin(theta)))
            step == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.close()
        return path
    }

    /// A closed outline traced from a radius for every angle (radians, anticlockwise from the right).
    static func polar(center: CGPoint, steps: Int = 360, radius: (Double) -> Double) -> NSBezierPath {
        let path = NSBezierPath()
        for step in 0...steps {
            let theta = Double(step) / Double(steps) * 2 * .pi
            let r = radius(theta)
            let point = CGPoint(x: center.x + CGFloat(r * cos(theta)), y: center.y + CGFloat(r * sin(theta)))
            step == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.close()
        path.lineJoinStyle = .round
        return path
    }

    /// A play triangle with rounded corners, its visual centre at `center`.
    static func play(center: CGPoint, size: CGFloat) -> NSBezierPath {
        let h = size, w = size * 0.92
        let left = center.x - w * 0.42
        let path = NSBezierPath()
        path.move(to: CGPoint(x: left, y: center.y + h / 2))
        path.line(to: CGPoint(x: left + w, y: center.y))
        path.line(to: CGPoint(x: left, y: center.y - h / 2))
        path.close()
        path.lineJoinStyle = .round
        return path
    }
}

/// The shapes the menu bar icon can take (the Icon tile in Settings). Each is an outline about 16 pt
/// across with room inside for the play and pause marks, and each turns with the music.
enum IconShape: String, CaseIterable {
    case cog, circle, square, star, flower, clover, sunburst

    var title: String {
        switch self {
        case .cog: "Cog"
        case .circle: "Circle"
        case .square: "Square"
        case .star: "Star"
        case .flower: "Flower"
        case .clover: "Clover"
        case .sunburst: "Sunburst"
        }
    }

    /// The outline's widest while it turns, stroke included. Measured once per shape.
    var inkWidth: CGFloat {
        if let known = Self.inkWidths[self] { return known }
        let widest = (0..<48).map { path(center: .zero, rotation: Double($0) / 48 * 2 * .pi).bounds.width }.max() ?? 16
        let width = widest + Ink.iconLineWidth
        Self.inkWidths[self] = width
        return width
    }
    private static var inkWidths: [IconShape: CGFloat] = [:]

    /// How far the outline's inside edge comes towards the centre at its nearest: the room the eyes have.
    var innerRadius: CGFloat {
        if let known = Self.innerRadii[self] { return known }
        let flat = path(center: .zero, rotation: 0).flattened
        var points = [NSPoint](repeating: .zero, count: 3)
        var first: NSPoint?, previous: NSPoint?
        var nearest = CGFloat.infinity
        for index in 0..<flat.elementCount {
            let point: NSPoint
            switch flat.element(at: index, associatedPoints: &points) {
            case .moveTo:
                first = points[0]
                previous = points[0]
                continue
            case .closePath:
                guard let first else { continue }
                point = first
            default:
                point = points[0]
            }
            if let previous { nearest = min(nearest, Self.distanceFromOrigin(previous, point)) }
            previous = point
        }
        let radius = nearest - Ink.iconLineWidth / 2
        Self.innerRadii[self] = radius
        return radius
    }
    private static var innerRadii: [IconShape: CGFloat] = [:]

    /// From the origin to the nearest point of the segment a–b.
    private static func distanceFromOrigin(_ a: NSPoint, _ b: NSPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y
        let length = dx * dx + dy * dy
        let t = length > 0 ? min(max(-(a.x * dx + a.y * dy) / length, 0), 1) : 0
        return hypot(a.x + t * dx, a.y + t * dy)
    }

    /// The icon's slot in the status item: just room for the outline (a hair of antialiasing aside).
    /// The icons either side hold their glyphs with no padding of their own, so any here showed as
    /// a wider gap after the icon. Even and whole, so the pill's 22 pt round end reaches a whole
    /// number of points past the item: windows sit on whole points, and a fraction put the pill's
    /// icon out of line with the item's.
    var slotWidth: CGFloat { 2 * ((inkWidth - 0.25) / 2).rounded(.up) }

    /// The outline around `center`, turned `rotation` radians anticlockwise.
    func path(center: CGPoint, rotation: Double = 0) -> NSBezierPath {
        switch self {
        case .cog:
            return Glyph.cookie(center: center, radius: 8, lobes: 8, depth: 0.16, rotation: rotation)
        case .circle:
            return NSBezierPath(ovalIn: NSRect(x: center.x - 7.6, y: center.y - 7.6, width: 15.2, height: 15.2))
        case .square:
            // A rounded square, a little smaller than the cog so it weighs the same.
            let path = NSBezierPath(roundedRect: NSRect(x: -7, y: -7, width: 14, height: 14), xRadius: 4.2, yRadius: 4.2)
            let turn = AffineTransform(rotationByRadians: CGFloat(rotation))
            path.transform(using: turn)
            path.transform(using: AffineTransform(translationByX: center.x, byY: center.y))
            return path
        case .star:
            // Five soft points (one straight up at rest), full enough for the marks inside.
            return Glyph.polar(center: center) { theta in
                let wave = (1 + cos(5 * (theta - rotation - .pi / 2))) / 2
                return 5.9 + 3.0 * pow(wave, 1.6)
            }
        case .flower:
            return Glyph.cookie(center: center, radius: 8.3, lobes: 6, depth: 0.3, rotation: rotation)
        case .clover:
            // Four round leaves meeting in pinched creases.
            return Glyph.polar(center: center) { theta in
                5.8 + 2.8 * pow(abs(cos(2 * (theta - rotation))), 0.55)
            }
        case .sunburst:
            return Glyph.polar(center: center) { theta in
                let wave = (1 + cos(12 * (theta - rotation))) / 2
                return 6.5 + 2.1 * pow(wave, 2.2)
            }
        }
    }
}

enum MenuIcon {
    private static var cache: [IconShape: NSImage] = [:]

    /// A shape for the Icon Shape menu: its outline, as a template so it tints like menu text.
    static func shape(_ shape: IconShape) -> NSImage {
        if let cached = cache[shape] { return cached }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.black.setStroke()
            let outline = shape.path(center: CGPoint(x: rect.midX, y: rect.midY))
            outline.lineWidth = 1.4
            outline.stroke()
            return true
        }
        image.isTemplate = true
        cache[shape] = image
        return image
    }
}

enum AppIcon {
    /// Writes every size of the app icon for `iconutil`.
    static func writeIconset(to directory: String) {
        let url = URL(fileURLWithPath: directory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let pixels = base * scale
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                if let data = render(pixels: pixels) { try? data.write(to: url.appendingPathComponent(name)) }
            }
        }
    }

    static func render(pixels: Int) -> Data? {
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: 1024, height: 1024)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])
    }

    /// Apple's grid (an 824 pt tile on a 1024 pt canvas) holding a cream Material cookie with a play
    /// triangle, on a violet-to-coral gradient with a sheen across the top.
    private static func draw() {
        let tileRect = NSRect(x: 100, y: 100, width: 824, height: 824)
        let radius = 0.2237 * 824
        let tile = NSBezierPath(roundedRect: tileRect, xRadius: radius, yRadius: radius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 28
        shadow.shadowOffset = NSSize(width: 0, height: -12)
        shadow.set()
        NSColor(srgbRed: 0.6, green: 0.4, blue: 0.85, alpha: 1).setFill()
        tile.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSGraphicsContext.saveGraphicsState()
        tile.addClip()
        NSGradient(colors: [
            NSColor(srgbRed: 0.95, green: 0.45, blue: 0.52, alpha: 1),
            NSColor(srgbRed: 0.62, green: 0.40, blue: 0.95, alpha: 1),
            NSColor(srgbRed: 0.42, green: 0.36, blue: 0.93, alpha: 1),
        ])?.draw(in: tileRect, angle: 90)

        // The cookie, with a soft shadow of its own.
        let center = CGPoint(x: 512, y: 500)
        let cookie = Glyph.cookie(center: center, radius: 292, lobes: 12, depth: 0.09)
        NSGraphicsContext.saveGraphicsState()
        let lift = NSShadow()
        lift.shadowColor = NSColor(srgbRed: 0.25, green: 0.1, blue: 0.45, alpha: 0.35)
        lift.shadowBlurRadius = 30
        lift.shadowOffset = NSSize(width: 0, height: -14)
        lift.set()
        NSColor(srgbRed: 1.0, green: 0.95, blue: 0.93, alpha: 1).setFill()
        cookie.fill()
        NSGraphicsContext.restoreGraphicsState()

        let triangle = Glyph.play(center: CGPoint(x: center.x + 14, y: center.y), size: 230)
        triangle.lineWidth = 56
        let ink = NSColor(srgbRed: 0.55, green: 0.33, blue: 0.86, alpha: 1)
        ink.setFill()
        ink.setStroke()
        triangle.fill()
        triangle.stroke()

        // Sheen over the top half.
        NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])?
            .draw(in: NSRect(x: tileRect.minX, y: tileRect.midY, width: tileRect.width, height: tileRect.height / 2), angle: -90)
        NSGraphicsContext.restoreGraphicsState()
    }
}

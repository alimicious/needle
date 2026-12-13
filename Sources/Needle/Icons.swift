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

enum MenuIcon {
    private static var cache: [Bool: NSImage] = [:]

    /// The menu bar glyph: a cookie outline holding play or pause. A template, so it tints like the
    /// system's own icons.
    static func glyph(playing: Bool) -> NSImage {
        if let cached = cache[playing] { return cached }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.black.set()
            let center = CGPoint(x: rect.midX, y: rect.midY)
            let outline = Glyph.cookie(center: center, radius: 8, lobes: 8, depth: 0.16)
            outline.lineWidth = 1.5
            outline.stroke()
            if playing {
                for dx in [-2.0, 2.0] {
                    NSBezierPath(roundedRect: NSRect(x: center.x + dx - 1, y: center.y - 3.25, width: 2, height: 6.5),
                                 xRadius: 1, yRadius: 1).fill()
                }
            } else {
                let triangle = Glyph.play(center: CGPoint(x: center.x + 0.4, y: center.y), size: 6.5)
                triangle.lineWidth = 1
                triangle.fill()
                triangle.stroke()
            }
            return true
        }
        image.isTemplate = true
        cache[playing] = image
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

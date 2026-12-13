import AppKit
import SwiftUI

/// `--render`: the menu bar item in its main states, on light and dark menu bars, plus the menu's
/// header and volume slider, the new-song card, every icon shape and the app icon. Made-up songs and
/// code-drawn artwork, so nothing depends on a music app.
enum Preview {
    @MainActor
    static func render(to path: String) {
        let base = path.hasSuffix(".png") ? String(path.dropLast(4)) : path
        let sunset = Track(id: "a", title: "Paper Lanterns Over the Harbour", artist: "Mira Coast",
                           album: "Low Tide Radio", duration: 224, artworkURL: nil)
        let night = Track(id: "b", title: "Glasshouse", artist: "Velvet Minor",
                          album: "After Hours", duration: 191, artworkURL: nil)
        let short = Track(id: "c", title: "Lumen", artist: "Oda", album: "Lumen", duration: 200, artworkURL: nil)
        func playing(_ track: Track? = nil) -> Player {
            Player(preview: .ready, track: track ?? sunset, playing: true, position: 83, artwork: art(.sunset))
        }
        // Each row: a player, how far the pill is out, the cog's angle, a scrub position, how far the
        // ticker has scrolled (nil: ticker off), and whether the volume shows in place of the time.
        let rows: [(Player, CGFloat, Double, Double?, CGFloat?, Bool)] = [
            (playing(), 0, 0.2, nil, nil, false),
            (playing(), 0, 0.2, nil, 0, false),
            (playing(), 0, 0.9, nil, 80, false),
            (playing(short), 0, 1.6, nil, 0, false),
            (playing(), 0.3, 1.5, nil, 0, false),
            (playing(), 1, 4.4, nil, 0, false),
            (playing(), 1, 4.4, 0.68, 0, false),
            (playing(), 1, 4.4, nil, 0, true),
            (Player(preview: .ready, track: short, playing: true, position: 83, artwork: art(.sunset), shape: .star), 1, 0.3, nil, 0, false),
            (Player(preview: .ready, track: short, playing: true, position: 83, artwork: art(.sunset), shape: .square), 0, 0.3, nil, 0, false),
            (Player(preview: .ready, track: night, playing: false, position: 141, artwork: art(.ocean)), 0, 0, nil, 0, false),
            (Player(preview: .needsPermission, track: nil, playing: false, position: 0, artwork: nil), 0, 0, nil, 0, false),
        ]
        let columnWidth: CGFloat = 380, barHeight: CGFloat = 24, rowGap: CGFloat = 16, margin: CGFloat = 20
        let size = NSSize(width: columnWidth * 2, height: margin * 2 + CGFloat(rows.count) * (barHeight + rowGap) - rowGap)
        let scale = 3
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (column, dark) in [false, true].enumerated() {
            let columnRect = NSRect(x: CGFloat(column) * columnWidth, y: 0, width: columnWidth, height: size.height)
            wallpaper(dark: dark).draw(in: columnRect, angle: -35)
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            for (index, row) in rows.enumerated() {
                let (player, reveal, spin, scrub, ticker, volume) = row
                player.titleInMenuBar = ticker != nil
                if let scrub, let track = player.track { player.scrubPosition = scrub * track.duration }
                let y = size.height - margin - CGFloat(index + 1) * barHeight - CGFloat(index) * rowGap
                appearance.performAsCurrentDrawingAppearance {
                    drawBar(player: player, reveal: reveal, spin: spin, scrub: scrub, volume: volume, ticker: ticker ?? 0, dark: dark, appearance: appearance,
                            in: NSRect(x: columnRect.minX + 12, y: y, width: columnWidth - 24, height: barHeight))
                }
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = "\(base)-menubar.png"
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        print("wrote \(out)")

        renderMenuHeader(to: "\(base)-menu.png", track: sunset)
        renderShapes(to: "\(base)-shapes.png")
        renderEyes(to: "\(base)-eyes.png")
        renderSettings(to: "\(base)-settings.png", track: sunset)

        if let icon = AppIcon.render(pixels: 512) {
            try? icon.write(to: URL(fileURLWithPath: "\(base)-icon.png"))
        }
    }

    /// The top of the right-click menu and its volume slider, light and dark, drawn by AppKit the way
    /// the menu draws them: once with a plain cover, once with a film still in letterbox bands, trimmed
    /// as the app trims it. Then the new-song card on stand-in glass (real glass can't be drawn
    /// offscreen), over the wallpaper.
    @MainActor
    private static func renderMenuHeader(to path: String, track: Track) {
        var parts: [(NSView, Bool, Bool)] = []  // view, dark, on glass
        for dark in [false, true] {
            for cover in [art(.sunset), Artwork.trimmingBands(art(.film))] {
                let player = Player(preview: .ready, track: track, playing: true, position: 83, artwork: cover)
                let host = NSHostingView(rootView: MenuHeader(player: player).environment(\.colorScheme, dark ? .dark : .light))
                host.frame = NSRect(origin: .zero, size: host.fittingSize)
                parts.append((host, dark, false))
            }
            parts.append((VolumeRow(volume: 62), dark, false))
        }
        for dark in [false, true] {
            let player = Player(preview: .ready, track: track, playing: true, position: 83, artwork: art(.sunset))
            let host = NSHostingView(rootView: SongCardView(player: player).environment(\.colorScheme, dark ? .dark : .light))
            host.frame = NSRect(origin: .zero, size: SongCard.size)
            parts.append((host, dark, true))
        }
        let scale = 3, pad: CGFloat = 12
        let width = (parts.map(\.0.frame.width).max() ?? 260) + pad * 2
        let height = parts.reduce(pad) { $0 + $1.0.frame.height + pad }
        guard let sheet = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(width) * scale, pixelsHigh: Int(height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        sheet.size = NSSize(width: width, height: height)
        var y = height
        for (view, dark, onGlass) in parts {
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            view.appearance = appearance
            view.layoutSubtreeIfNeeded()
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width) * scale, pixelsHigh: Int(view.bounds.height) * scale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0) else { continue }
            rep.size = view.bounds.size
            appearance.performAsCurrentDrawingAppearance { view.cacheDisplay(in: view.bounds, to: rep) }
            let band = NSRect(x: 0, y: y - view.frame.height - pad, width: width, height: view.frame.height + pad)
            let rect = NSRect(x: pad, y: y - pad - view.frame.height, width: view.frame.width, height: view.frame.height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
            if onGlass {
                wallpaper(dark: dark).draw(in: band, angle: -35)
                NSColor.white.withAlphaComponent(dark ? 0.16 : 0.55).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18).fill()
            } else {
                NSColor(white: dark ? 0.17 : 0.93, alpha: 1).setFill()
                band.fill()
            }
            rep.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
            y -= view.frame.height + pad
        }
        try? sheet.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }

    /// The settings tiles on stand-in glass, light and dark.
    @MainActor
    private static func renderSettings(to path: String, track: Track) {
        let player = Player(preview: .ready, track: track, playing: true, position: 83, artwork: art(.sunset), shape: .flower)
        player.titleInMenuBar = true
        let clock = CogClock()
        clock.freeze(at: -0.35)
        let model = SettingsModel(player: player, updates: Updates(), clock: clock)
        GlassPreview.render(SettingsView(model: model, player: player), width: SettingsPanel.width, to: path)
        print("wrote \(path)")
    }

    /// The eyes through a blink and a glance, on two shapes, light and dark.
    @MainActor
    private static func renderEyes(to path: String) {
        let looks = [Look(), Look(shut: 0.35), Look(shut: 0.7), Look(shut: 1), Look(shut: 0.5),
                     Look(glance: 0.5), Look(glance: 1), Look(glance: -1),
                     Look(wide: 0.5), Look(wide: 1), Look(wide: 1.1, lift: 1.6), Look(shut: 0.6, wide: 0.4)]
        let rows: [(IconShape, Bool)] = IconShape.allCases.map { ($0, false) } + [(.cog, true), (.square, true)]
        let cell: CGFloat = 30, scale = 6
        let size = NSSize(width: cell * CGFloat(looks.count), height: cell * CGFloat(rows.count))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (row, (shape, dark)) in rows.enumerated() {
            let y = size.height - cell * CGFloat(row + 1)
            NSColor(white: dark ? 0.12 : 0.9, alpha: 1).setFill()
            NSRect(x: 0, y: y, width: size.width, height: cell).fill()
            for (column, look) in looks.enumerated() {
                let rect = NSRect(x: CGFloat(column) * cell + (cell - shape.slotWidth) / 2, y: y + (cell - 22) / 2, width: shape.slotWidth, height: 22)
                Ink.drawCog(in: rect, angle: -0.35, playing: true, ink: dark ? .white : .black, pressed: false, shape: shape, look: look)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }

    /// Every icon shape at menu bar size, paused and playing (turned a little), light and dark.
    @MainActor
    private static func renderShapes(to path: String) {
        let cell: CGFloat = 30, scale = 6
        let shapes = IconShape.allCases
        let size = NSSize(width: cell * CGFloat(shapes.count), height: cell * 4)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for row in 0..<4 {
            let dark = row >= 2, playing = row % 2 == 1
            let y = size.height - cell * CGFloat(row + 1)
            NSColor(white: dark ? 0.12 : 0.9, alpha: 1).setFill()
            NSRect(x: 0, y: y, width: size.width, height: cell).fill()
            for (column, shape) in shapes.enumerated() {
                let rect = NSRect(x: CGFloat(column) * cell + (cell - shape.slotWidth) / 2, y: y + (cell - 22) / 2, width: shape.slotWidth, height: 22)
                Ink.drawCog(in: rect, angle: playing ? -0.35 : 0, playing: playing, ink: dark ? .white : .black, pressed: false, shape: shape)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        print("wrote \(path)")
    }

    /// One menu bar: a frosted band with a clock on the right and Needle's item just left of it.
    @MainActor
    private static func drawBar(player: Player, reveal: CGFloat, spin: Double, scrub: Double?, volume: Bool = false, ticker: CGFloat, dark: Bool, appearance: NSAppearance, in rect: NSRect) {
        NSColor.white.withAlphaComponent(dark ? 0.06 : 0.28).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        let clockFont = NSFont.systemFont(ofSize: 13, weight: .medium)
        let clock = "Sat 13 Dec  00:41" as NSString
        let clockSize = clock.size(withAttributes: [.font: clockFont])
        clock.draw(at: NSPoint(x: rect.maxX - clockSize.width - 10, y: rect.midY - clockSize.height / 2),
                   withAttributes: [.font: clockFont, .foregroundColor: NSColor.labelColor])

        let cog = CogClock()
        cog.freeze(at: spin)
        let right = rect.maxX - clockSize.width - 22
        let strip = MenuBarStrip(player: player, clock: cog)
        strip.appearance = appearance
        strip.frame = NSRect(x: 0, y: 0, width: player.iconShape.slotWidth, height: rect.height)
        strip.settleForRender(tickerOffset: ticker)
        strip.pillShowing = reveal > 0
        draw(at: NSPoint(x: right - strip.restingLength, y: rect.minY)) { strip.drawForRender() }

        guard reveal > 0 else { return }
        let pill = PillView(player: player, clock: cog)
        pill.appearance = appearance
        pill.frame = NSRect(x: 0, y: 0, width: PillView.fullWidth, height: rect.height)
        pill.settle(reveal: reveal, scrubbing: scrub, showingVolume: volume)
        pill.drawUnder = { icon, ink, fade in strip.drawTicker(beside: icon, ink: ink, fade: fade) }
        let origin = NSPoint(x: right + PillView.overhang(for: player.iconShape) - PillView.fullWidth, y: rect.minY)
        draw(at: origin) { pill.drawUnderForRender() }
        // Stand-in for the glass, which can't be drawn offscreen.
        let glass = pill.pillRect.offsetBy(dx: origin.x, dy: origin.y)
        NSColor.white.withAlphaComponent(dark ? 0.16 : 0.5).setFill()
        NSBezierPath(roundedRect: glass, xRadius: glass.height / 2, yRadius: glass.height / 2).fill()
        NSColor.white.withAlphaComponent(dark ? 0.22 : 0.8).setStroke()
        NSBezierPath(roundedRect: glass.insetBy(dx: 0.5, dy: 0.5), xRadius: glass.height / 2, yRadius: glass.height / 2).stroke()
        draw(at: origin) { pill.drawForRender() }
    }

    private static func draw(at origin: NSPoint, _ body: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        let move = NSAffineTransform()
        move.translateX(by: origin.x, yBy: origin.y)
        move.concat()
        body()
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func wallpaper(dark: Bool) -> NSGradient {
        dark
            ? NSGradient(colors: [NSColor(srgbRed: 0.07, green: 0.09, blue: 0.24, alpha: 1), NSColor(srgbRed: 0.30, green: 0.11, blue: 0.30, alpha: 1)])!
            : NSGradient(colors: [NSColor(srgbRed: 0.62, green: 0.74, blue: 1.0, alpha: 1), NSColor(srgbRed: 0.97, green: 0.80, blue: 0.88, alpha: 1)])!
    }

    enum Art { case sunset, ocean, film }

    /// Stand-in album covers drawn in code.
    static func art(_ kind: Art) -> NSImage {
        NSImage(size: NSSize(width: 600, height: 600), flipped: false) { rect in
            switch kind {
            case .sunset:
                NSGradient(colors: [
                    NSColor(srgbRed: 0.98, green: 0.62, blue: 0.30, alpha: 1),
                    NSColor(srgbRed: 0.93, green: 0.35, blue: 0.40, alpha: 1),
                    NSColor(srgbRed: 0.45, green: 0.18, blue: 0.45, alpha: 1),
                ])?.draw(in: rect, angle: -90)
                NSColor(srgbRed: 1, green: 0.85, blue: 0.55, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 190, y: 230, width: 220, height: 220)).fill()
                NSColor(srgbRed: 0.30, green: 0.12, blue: 0.32, alpha: 1).setFill()
                for i in 0..<5 {
                    NSRect(x: 0, y: 60 + i * 34, width: 600, height: 14 - i * 2).fill()
                }
                NSRect(x: 0, y: 0, width: 600, height: 60).fill()
            case .film:
                // A wide still in black letterbox bands, the kind of cover the app trims.
                NSColor.black.setFill()
                rect.fill()
                let still = NSRect(x: 0, y: 140, width: 600, height: 320)
                NSGradient(colors: [
                    NSColor(srgbRed: 0.98, green: 0.74, blue: 0.48, alpha: 1),
                    NSColor(srgbRed: 0.55, green: 0.36, blue: 0.62, alpha: 1),
                ])?.draw(in: still, angle: -90)
                NSColor(srgbRed: 1, green: 0.93, blue: 0.75, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 330, y: 270, width: 110, height: 110)).fill()
                NSColor(srgbRed: 0.22, green: 0.14, blue: 0.30, alpha: 1).setFill()
                let hills = NSBezierPath()
                hills.move(to: NSPoint(x: 0, y: 140))
                hills.line(to: NSPoint(x: 0, y: 250))
                hills.curve(to: NSPoint(x: 600, y: 220), controlPoint1: NSPoint(x: 200, y: 330), controlPoint2: NSPoint(x: 380, y: 160))
                hills.line(to: NSPoint(x: 600, y: 140))
                hills.close()
                hills.fill()
            case .ocean:
                NSGradient(colors: [
                    NSColor(srgbRed: 0.05, green: 0.12, blue: 0.28, alpha: 1),
                    NSColor(srgbRed: 0.10, green: 0.45, blue: 0.62, alpha: 1),
                ])?.draw(in: rect, angle: 90)
                NSColor(srgbRed: 0.55, green: 0.90, blue: 0.95, alpha: 0.85).setStroke()
                for i in 0..<6 {
                    let wave = NSBezierPath()
                    wave.lineWidth = 10
                    let y = 120 + CGFloat(i) * 70
                    wave.move(to: NSPoint(x: -20, y: y))
                    wave.curve(to: NSPoint(x: 620, y: y), controlPoint1: NSPoint(x: 200, y: y + 60), controlPoint2: NSPoint(x: 400, y: y - 60))
                    wave.stroke()
                }
            }
            return true
        }
    }
}

import AppKit
import SwiftUI

/// Material-style dynamic colour: one seed hue taken from the album art, turned into a few tones that
/// read on glass in light and dark. Each tone takes the colour scheme explicitly, so `--render`
/// previews come out the same as the app.
struct Palette: Equatable {
    var hue: Double         // 0...1
    var saturation: Double  // 0...1; near 0 means grey artwork, which gets a neutral palette

    /// Before any artwork has loaded: a soft violet, close to Material's baseline seed.
    static let fallback = Palette(hue: 0.72, saturation: 0.55)

    private var chroma: Double { min(max(saturation, 0), 0.9) }

    /// Wave, thumb and the play button's fill. Tones are set by luminance, not HSB brightness, the
    /// way Material's tones work: an orange and a blue at the same tone look equally strong, and the
    /// glyph on top keeps its contrast (dark orange at a fixed brightness turned brown).
    func primary(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? tone(chroma * 0.6, luminance: 0.45)
            : tone(min(chroma * 1.1, 0.85), luminance: 0.2)
    }

    /// The glyph on the play button.
    func onPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? tone(min(chroma, 0.7), luminance: 0.03) : .white
    }

    /// Unplayed track, empty art and other quiet fills.
    func container(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? tone(chroma * 0.45, luminance: 0.1).opacity(0.8)
            : tone(chroma * 0.4, luminance: 0.6).opacity(0.8)
    }

    /// A faint wash for the panel's own glass, so the whole surface takes on the song's colour.
    var glassTint: NSColor {
        NSColor(hue: hue, saturation: chroma * 0.8, brightness: 0.62, alpha: chroma < 0.08 ? 0 : 0.16)
    }

    /// The wave and handle in the menu bar, which sits on the wallpaper: a light tone when the menu
    /// bar's text is white, a deep one when it's black.
    func menuBarAccent(dark: Bool) -> NSColor {
        dark
            ? nsTone(min(chroma * 0.75, 0.6), luminance: 0.5)
            : nsTone(min(chroma * 1.1, 0.85), luminance: 0.16)
    }

    /// The colour of this hue and saturation whose relative luminance is closest to `target`.
    private func tone(_ saturation: Double, luminance target: Double) -> Color {
        Color(hue: hue, saturation: saturation, brightness: brightness(saturation, luminance: target))
    }

    private func nsTone(_ saturation: Double, luminance target: Double) -> NSColor {
        NSColor(hue: hue, saturation: saturation, brightness: brightness(saturation, luminance: target), alpha: 1)
    }

    private func brightness(_ saturation: Double, luminance target: Double) -> Double {
        var low = 0.0, high = 1.0
        for _ in 0..<20 {
            let mid = (low + high) / 2
            if Self.luminance(hue, saturation, mid) < target { low = mid } else { high = mid }
        }
        return (low + high) / 2
    }

    static func luminance(_ h: Double, _ s: Double, _ v: Double) -> Double {
        let (r, g, b) = rgb(h, s, v)
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    private static func rgb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
        let sector = (h * 6).truncatingRemainder(dividingBy: 6)
        let c = v * s, x = c * (1 - abs(sector.truncatingRemainder(dividingBy: 2) - 1)), m = v - c
        let (r, g, b): (Double, Double, Double)
        switch Int(sector) {
        case 0: (r, g, b) = (c, x, 0)
        case 1: (r, g, b) = (x, c, 0)
        case 2: (r, g, b) = (0, c, x)
        case 3: (r, g, b) = (0, x, c)
        case 4: (r, g, b) = (x, 0, c)
        default: (r, g, b) = (c, 0, x)
        }
        return (r + m, g + m, b + m)
    }

    // MARK: Extraction

    /// The most vivid common hue in `image`: pixels vote for one of 36 hue bins, weighted towards
    /// saturated, reasonably bright ones; the winning neighbourhood's average hue becomes the seed.
    static func from(_ image: NSImage) -> Palette {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .fallback }
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return .fallback }

        let bins = 36
        var weight = [Double](repeating: 0, count: bins)
        var sat = [Double](repeating: 0, count: bins)
        var hueX = [Double](repeating: 0, count: bins)
        var hueY = [Double](repeating: 0, count: bins)
        var total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255, g = Double(pixels[i + 1]) / 255, b = Double(pixels[i + 2]) / 255
            let (h, s, v) = hsv(r, g, b)
            guard v > 0.18, s > 0.15 else { continue }
            let w = s * s * min(v * 1.2, 1)
            let bin = min(Int(h * Double(bins)), bins - 1)
            weight[bin] += w
            sat[bin] += s * w
            hueX[bin] += cos(h * 2 * .pi) * w
            hueY[bin] += sin(h * 2 * .pi) * w
            total += w
        }
        // Grey or nearly grey art: a neutral palette, as Material does.
        guard total > 6 else { return Palette(hue: 0, saturation: 0) }

        var best = 0
        var bestScore = -1.0
        for i in 0..<bins {
            let score = weight[(i + bins - 1) % bins] + weight[i] + weight[(i + 1) % bins]
            if score > bestScore { best = i; bestScore = score }
        }
        var x = 0.0, y = 0.0, w = 0.0, s = 0.0
        for offset in -1...1 {
            let i = (best + offset + bins) % bins
            x += hueX[i]; y += hueY[i]; w += weight[i]; s += sat[i]
        }
        var hue = atan2(y, x) / (2 * .pi)
        if hue < 0 { hue += 1 }
        return Palette(hue: hue, saturation: w > 0 ? s / w : 0.5)
    }

    private static func hsv(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let maxC = max(r, g, b), minC = min(r, g, b), delta = maxC - minC
        guard delta > 0.0001 else { return (0, 0, maxC) }
        var h: Double
        if maxC == r { h = (g - b) / delta } else if maxC == g { h = 2 + (b - r) / delta } else { h = 4 + (r - g) / delta }
        h /= 6
        if h < 0 { h += 1 }
        return (h, delta / maxC, maxC)
    }
}

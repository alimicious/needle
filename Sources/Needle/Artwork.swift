import AppKit

/// Album art clean-up.
enum Artwork {
    /// Some covers are a film still with its letterbox bands baked into the square: flat bars across
    /// the top and bottom (or down the sides). This cuts them off, so the picture fills Needle's
    /// rounded square. Bands only count when both edges have them, in the same colour and about the
    /// same depth, and the picture between them runs right out to the other two edges. A small
    /// design on a plain background (a minimalist cover) or a picture in a frame has background down
    /// those edges too, so it's left alone.
    static func trimmingBands(_ image: NSImage) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let sample = Sample(cg, maxSide: 256) else { return image }
        var crop = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
        // One more sample pixel than the band, which takes the soft row where band meets picture.
        if let (top, bottom) = sample.bands(alongRows: true) {
            let scale = Double(cg.height) / Double(sample.height)
            let cutTop = (Double(top + 1) * scale).rounded(.up), cutBottom = (Double(bottom + 1) * scale).rounded(.up)
            crop.origin.y = cutTop
            crop.size.height = Double(cg.height) - cutTop - cutBottom
        }
        if let (left, right) = sample.bands(alongRows: false) {
            let scale = Double(cg.width) / Double(sample.width)
            let cutLeft = (Double(left + 1) * scale).rounded(.up), cutRight = (Double(right + 1) * scale).rounded(.up)
            crop.origin.x = cutLeft
            crop.size.width = Double(cg.width) - cutLeft - cutRight
        }
        guard crop.size != CGSize(width: cg.width, height: cg.height), crop.width >= 16, crop.height >= 16,
              let cut = cg.cropping(to: crop) else { return image }
        return NSImage(cgImage: cut, size: NSSize(width: cut.width, height: cut.height))
    }
}

/// A small copy of an image to measure, as 8-bit RGBA with the top row first.
private struct Sample {
    let width: Int
    let height: Int
    private let pixels: [UInt8]

    /// How far a channel may stray and still be "the same colour" (JPEG noise in a flat band).
    static let tolerance = 24

    struct Colour {
        var r, g, b: Int
        func distance(to other: Colour) -> Int { max(abs(r - other.r), abs(g - other.g), abs(b - other.b)) }
    }

    init?(_ image: CGImage, maxSide: Int) {
        let scale = min(1, Double(maxSide) / Double(max(image.width, image.height)))
        let width = max(Int((Double(image.width) * scale).rounded()), 1)
        let height = max(Int((Double(image.height) * scale).rounded()), 1)
        guard width >= 16, height >= 16 else { return nil }
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = buffer.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        pixels = buffer
    }

    func colour(_ x: Int, _ y: Int) -> Colour {
        let i = (y * width + x) * 4
        return Colour(r: Int(pixels[i]), g: Int(pixels[i + 1]), b: Int(pixels[i + 2]))
    }

    /// The depth of matching bands at both ends, in sample pixels: along rows means bands across the
    /// top and bottom, otherwise down the left and right. Nil when there aren't any.
    func bands(alongRows: Bool) -> (Int, Int)? {
        let lines = alongRows ? height : width  // how many rows (or columns) there are
        let length = alongRows ? width : height  // and how long each one is
        func pixel(_ line: Int, _ i: Int) -> Colour { alongRows ? colour(i, line) : colour(line, i) }

        func average(_ line: Int) -> Colour {
            var r = 0, g = 0, b = 0
            for i in 0..<length {
                let c = pixel(line, i)
                r += c.r; g += c.g; b += c.b
            }
            return Colour(r: r / length, g: g / length, b: b / length)
        }
        /// At least 97% of the line is the band's colour.
        func flat(_ line: Int, _ band: Colour) -> Bool {
            var off = 0
            for i in 0..<length where pixel(line, i).distance(to: band) > Self.tolerance {
                off += 1
                if off * 100 > length * 3 { return false }
            }
            return true
        }
        func depth(from start: Int, step: Int) -> (Int, Colour) {
            let band = average(start)
            var count = 0
            while count < lines / 2, flat(start + count * step, band) { count += 1 }
            return (count, band)
        }

        let (near, nearColour) = depth(from: 0, step: 1)
        let (far, farColour) = depth(from: lines - 1, step: -1)
        let thinnest = max(2, Int(Double(lines) * 0.02)), thickest = Int(Double(lines) * 0.35)
        guard near >= thinnest, far >= thinnest, near <= thickest, far <= thickest,
              abs(near - far) <= max(2, Int(Double(lines) * 0.03)),
              nearColour.distance(to: farColour) <= Self.tolerance else { return nil }

        // Between the bands, the picture has to reach the other two edges: mostly not band colour
        // there. (One pixel in, clear of any resampling fringe.)
        var same = 0, total = 0
        for line in near..<(lines - far) {
            for i in [1, length - 2] {
                total += 1
                if pixel(line, i).distance(to: nearColour) <= Self.tolerance { same += 1 }
            }
        }
        guard total > 0, same * 10 < total * 8 else { return nil }
        return (near, far)
    }
}

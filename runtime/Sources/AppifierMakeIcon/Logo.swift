import AppKit

/// A logo without the space around it, ready to be put on something white.
struct Logo {
    let image: CGImage
    /// How well it fits. The best of several logos has the highest score.
    let score: Int

    /// Smaller images look blurry even at the usual sizes of the Dock.
    static let minimumWidth = 120
    private static let canvas = 1024

    /// Nil if the file is not an image, is empty, or is too small.
    init?(contentsOf url: URL) {
        guard let image = NSImage(contentsOf: url), image.size.width > 0, image.size.height > 0 else { return nil }
        let sizes = image.representations.map { max($0.pixelsWide, $0.pixelsHigh) }
        // Vector images have no pixels.
        let isVector = url.pathExtension.lowercased() == "svg"
        let pixels = isVector ? Self.canvas : sizes.max() ?? 0
        guard pixels >= Self.minimumWidth else { return nil }

        let scale = CGFloat(Self.canvas) / max(image.size.width, image.size.height)
        let width = max(1, Int(image.size.width * scale)), height = max(1, Int(image.size.height * scale))
        var bitmap = Bitmap(width: width, height: height)
        bitmap.draw { image.draw(in: CGRect(x: 0, y: 0, width: width, height: height)) }

        let hasBackground = bitmap.border.filter { $0.alpha > 0.9 }.count > bitmap.border.count * 9 / 10
        let isOnWhite = hasBackground && bitmap.border.allSatisfy(\.isWhite)
        guard let content = bitmap.bounds(where: { isOnWhite ? !$0.isWhite : $0.alpha > 0.05 }) else { return nil }

        // White parts would disappear, unless other colors surround them.
        let outline = hasBackground ? [] : bitmap.outline
        let isWhite = outline.filter(\.isWhite).count > outline.count / 3
        if isWhite { bitmap.darkenGrays() }

        let hasCorners = hasBackground && !isOnWhite && bitmap.corners.allSatisfy { $0.alpha > 0.9 }
        guard let cropped = bitmap.image(cornerRadius: hasCorners ? 0.22 : 0)?.cropping(to: content) else { return nil }
        self.image = cropped
        let isWide = max(content.width, content.height) > 1.6 * min(content.width, content.height)
        score = (isWide ? 0 : 8) + (hasBackground ? 0 : 4) + (isWhite ? 0 : 2) + (pixels >= 512 ? 1 : 0)
    }
}

/// Pixels that can be looked at and changed. The first row is the top one.
private struct Bitmap {
    struct Pixel {
        var red, green, blue, alpha: Double

        /// Seen on white, this can hardly be told from it.
        var isWhite: Bool { alpha > 0.5 && min(red, green, blue) > 0.9 }
        var isGray: Bool { max(red, green, blue) - min(red, green, blue) < 0.1 }
    }

    let width: Int, height: Int
    private let context: CGContext

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.interpolationQuality = .high
    }

    func draw(_ actions: () -> Void) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        // Logos that adapt to dark mode must use their colors for a white page.
        NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance(actions)
        NSGraphicsContext.restoreGraphicsState()
    }

    private var bytes: UnsafeMutablePointer<UInt8> { context.data!.assumingMemoryBound(to: UInt8.self) }

    subscript(x: Int, y: Int) -> Pixel {
        let pixel = bytes + (y * width + x) * 4
        let alpha = Double(pixel[3]) / 255
        let color = { (index: Int) in alpha == 0 ? 0 : min(1, Double(pixel[index]) / 255 / alpha) }
        return Pixel(red: color(0), green: color(1), blue: color(2), alpha: alpha)
    }

    var corners: [Pixel] { [self[1, 1], self[width - 2, 1], self[1, height - 2], self[width - 2, height - 2]] }

    /// Two pixels in, because the outermost ones are often blended with nothing.
    var border: [Pixel] {
        guard width > 8, height > 8 else { return [] }
        return (2..<width - 2).flatMap { [self[$0, 2], self[$0, height - 3]] } + (2..<height - 2).flatMap { [self[2, $0], self[width - 3, $0]] }
    }

    /// The pixels just inside of the edges of everything that is drawn.
    var outline: [Pixel] {
        let inset = 4
        guard width > 2 * inset, height > 2 * inset else { return [] }
        var result: [Pixel] = []
        for y in stride(from: inset, to: height - inset, by: 2) {
            for x in stride(from: inset, to: width - inset, by: 2) where self[x, y].alpha > 0.95 {
                if [(inset, 0), (-inset, 0), (0, inset), (0, -inset)].contains(where: { self[x + $0, y + $1].alpha < 0.05 }) {
                    result.append(self[x, y])
                }
            }
        }
        return result
    }

    func bounds(where isContent: (Pixel) -> Bool) -> CGRect? {
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width where isContent(self[x, y]) {
                (left, right, top, bottom) = (min(left, x), max(right, x), min(top, y), max(bottom, y))
            }
        }
        return right < 0 ? nil : CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }

    /// Turns white into almost black and the other way around, and keeps colors.
    mutating func darkenGrays() {
        for y in 0..<height {
            for x in 0..<width where self[x, y].isGray {
                let pixel = bytes + (y * width + x) * 4
                for index in 0..<3 { pixel[index] = UInt8(Double(pixel[3] - min(pixel[index], pixel[3])) * 0.85 + Double(pixel[3]) * 0.12) }
            }
        }
    }

    func image(cornerRadius: CGFloat) -> CGImage? {
        guard cornerRadius > 0 else { return context.makeImage() }
        let rounded = Bitmap(width: width, height: height)
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        rounded.context.addPath(roundedRectangle(area, radius: cornerRadius * CGFloat(min(width, height))))
        rounded.context.clip()
        rounded.context.draw(context.makeImage()!, in: area)
        return rounded.context.makeImage()
    }
}

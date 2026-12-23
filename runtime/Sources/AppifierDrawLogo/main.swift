// Draws the only layer of the icon of an app: its logo on white.
//
//     AppifierDrawLogo <output.png> <app name> [<possible logo> ...]
//
// Prints the file it used, or nothing when it had to draw the initial.
import AppKit
import SwiftUI

/// The shape of Mac icons, with corners that start more gently than a circle.
func roundedRectangle(_ area: CGRect, radius: CGFloat) -> CGPath {
    RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: area).cgPath
}

func initial(of name: String) -> CGImage {
    let size = 600.0
    let font = NSFont.systemFont(ofSize: size, weight: .semibold)
    let rounded = font.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? font
    let text = NSAttributedString(string: name.prefix(1).uppercased(), attributes: [
        .font: rounded, .foregroundColor: NSColor(srgbRed: 0.25, green: 0.27, blue: 0.31, alpha: 1),
    ])
    let line = CTLineCreateWithAttributedString(text)
    let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let context = makeContext(width: Int(bounds.width) + 2, height: Int(bounds.height) + 2)
    context.textPosition = CGPoint(x: 1 - bounds.minX, y: 1 - bounds.minY)
    CTLineDraw(line, context)
    return context.makeImage()!
}

func makeContext(width: Int, height: Int) -> CGContext {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    return context
}

/// The logo in the middle of a white square. Icon Composer files can have a white
/// background of their own, but macOS replaces that in tinted and clear icons, where
/// dark logos could not be seen then.
func layer(with logo: CGImage) -> CGImage {
    let size = 1024.0
    let context = makeContext(width: Int(size), height: Int(size))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: size, height: size))
    // All logos cover about the same area, but wide ones stay clear of the edges.
    let width = CGFloat(logo.width), height = CGFloat(logo.height)
    let scale = min(0.60 / (width * height).squareRoot(), 0.76 / max(width, height)) * size
    let area = CGSize(width: width * scale, height: height * scale)
    context.draw(logo, in: CGRect(x: (size - area.width) / 2, y: (size - area.height) / 2, width: area.width, height: area.height))
    return context.makeImage()!
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: AppifierDrawLogo <output.png> <app name> [<possible logo> ...]\n".utf8))
    exit(2)
}
var best: (file: String, logo: Logo)?
for file in arguments.dropFirst(2) {
    if let logo = Logo(contentsOf: URL(filePath: file)), logo.score > best?.logo.score ?? -1 { best = (file, logo) }
}
do {
    let image = layer(with: best?.logo.image ?? initial(of: arguments[arguments.startIndex + 1]))
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(filePath: arguments.first!))
    if let best { print(best.file) }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}

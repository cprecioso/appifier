// Draws the icon of an app: its logo on a white plate.
//
//     AppifierMakeIcon <output.icns> <app name> [<possible logo> ...]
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

func icon(with logo: CGImage, size: Int) -> CGImage {
    let context = makeContext(width: size, height: size)
    // Apple's template: a plate of 824 points in a square of 1024, with a soft shadow.
    let unit = CGFloat(size) / 1024
    let plate = CGRect(x: 100 * unit, y: 100 * unit, width: 824 * unit, height: 824 * unit)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10 * unit), blur: 24 * unit, color: CGColor(gray: 0, alpha: 0.3))
    context.addPath(roundedRectangle(plate, radius: 186 * unit))
    context.setFillColor(CGColor(gray: 1, alpha: 1))
    context.fillPath()
    context.restoreGState()

    // All logos cover about the same area, but wide ones stay clear of the edges.
    let width = CGFloat(logo.width), height = CGFloat(logo.height)
    let scale = min(0.60 / (width * height).squareRoot(), 0.76 / max(width, height)) * plate.width
    let area = CGSize(width: width * scale, height: height * scale)
    context.draw(logo, in: CGRect(x: plate.midX - area.width / 2, y: plate.midY - area.height / 2, width: area.width, height: area.height))
    return context.makeImage()!
}

func write(_ logo: CGImage, to output: URL) throws {
    let folder = output.deletingPathExtension().appendingPathExtension("iconset")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // macOS makes the smaller sizes itself. It would not recognize the shape of
    // the plate in 16 or 32 pixels, and put it on a gray plate of its own.
    for points in [128, 256, 512] {
        for scale in [1, 2] {
            let image = NSBitmapImageRep(cgImage: icon(with: logo, size: points * scale))
            let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
            try image.representation(using: .png, properties: [:])!.write(to: folder.appending(path: name))
        }
    }
    let iconutil = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["--convert", "icns", "--output", output.path(percentEncoded: false), folder.path(percentEncoded: false)])
    iconutil.waitUntilExit()
    guard iconutil.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count >= 2 else {
    FileHandle.standardError.write(Data("usage: AppifierMakeIcon <output.icns> <app name> [<possible logo> ...]\n".utf8))
    exit(2)
}
var best: (file: String, logo: Logo)?
for file in arguments.dropFirst(2) {
    if let logo = Logo(contentsOf: URL(filePath: file)), logo.score > best?.logo.score ?? -1 { best = (file, logo) }
}
do {
    try write(best?.logo.image ?? initial(of: arguments[arguments.startIndex + 1]), to: URL(filePath: arguments.first!))
    if let best { print(best.file) }
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}

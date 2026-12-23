// Reads the words in a photo of a window, to check what people really see.
//
//     screen <image>        prints [{text, x, y}], from 0 to 1, from the top left
import AppKit
import Vision

guard let image = NSImage(contentsOfFile: CommandLine.arguments[1])?.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    print("[]")  // The window is not there yet, or not any more.
    exit(0)
}
let request = VNRecognizeTextRequest()
request.usesLanguageCorrection = false
try VNImageRequestHandler(cgImage: image).perform([request])
let words = (request.results ?? []).map { ["text": $0.topCandidates(1)[0].string, "x": $0.boundingBox.midX, "y": 1 - $0.boundingBox.midY] as [String: Any] }
print(String(decoding: try JSONSerialization.data(withJSONObject: words), as: UTF8.self))

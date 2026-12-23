import AppKit

/// Shows the logs of an encrypted document, which have no files on the Mac.
@MainActor
final class TextWindowController: NSWindowController {
    private let textView: NSTextView

    init(title: String) {
        let scroll = NSTextView.scrollableTextView()
        textView = scroll.documentView as? NSTextView ?? NSTextView()
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = title
        window.contentView = scroll
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    var text: String {
        get { textView.string }
        set {
            textView.string = newValue
            textView.scrollToEndOfDocument(nil)
        }
    }
}

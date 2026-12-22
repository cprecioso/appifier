import AppKit
import AppifierCore
import SwiftUI

/// The window of a document: progress while it starts, then the web page.
@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    private let session: LibrarySession
    private let library: LibraryPackage
    private let manifest: Manifest
    private var observation: Task<Void, Never>?
    private(set) var browser: BrowserViewController?

    init(session: LibrarySession, library: LibraryPackage, manifest: Manifest) {
        self.session = session
        self.library = library
        self.manifest = manifest
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 860),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.contentMinSize = NSSize(width: 480, height: 360)
        super.init(window: window)
        window.delegate = self
        window.center()
        window.setFrameAutosaveName("Library")
        observation = Task { [weak self] in
            for await state in session.states { self?.show(state) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func show(_ state: LibrarySession.State) {
        switch state {
        case .running(let transport):
            guard browser == nil else { return }
            let browser = BrowserViewController(
                transport: transport,
                storeIdentifier: library.copyIdentifier,
                downloadsDirectory: manifest.automation ? AutomationServer.downloadsDirectory : .downloadsDirectory,
                isInspectable: manifest.automation)
            if manifest.automation { AutomationServer.keepActive(browser.webView) }
            self.browser = browser
            setContent(browser)
        default:
            browser?.close()
            browser = nil
            let view = StatusView(
                appName: manifest.app.name, state: state,
                retry: { [session] in Task { await session.start() } },
                showLogs: { [weak self] in self?.showLogs(nil) })
            if let host = contentViewController as? NSHostingController<StatusView> {
                host.rootView = view
            } else {
                let host = NSHostingController(rootView: view)
                host.sizingOptions = []
                setContent(host)
            }
        }
    }

    /// Replaces the content without letting it change the window's size.
    private func setContent(_ controller: NSViewController) {
        guard let window else { return }
        let frame = window.frame
        contentViewController = controller
        window.setFrame(frame, display: true)
    }

    @objc func showLogs(_ sender: Any?) {
        NSWorkspace.shared.open(session.logDirectory)
    }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task {
            guard let document = document as? LibraryDocument else { return }
            await document.shutDown()
            observation?.cancel()
            document.close()
        }
        return false
    }
}

import AppKit
import AppifierCore
import SwiftUI
import WebKit

/// The window of a document: progress while it starts, then the web page.
@MainActor
final class LibraryWindowController: NSWindowController, NSWindowDelegate {
    private let session: LibrarySession
    private let library: LibraryPackage
    private let manifest: Manifest
    private var observation: Task<Void, Never>?
    private(set) var browser: BrowserViewController?
    /// Nil if the document is not encrypted. It survives a restart of the services.
    private let webData: EncryptedWebData?
    private var hasRestoredWebData = false
    private var logs: TextWindowController?

    init(session: LibrarySession, library: LibraryPackage, manifest: Manifest) {
        self.session = session
        self.library = library
        self.manifest = manifest
        webData = library.isEncrypted ? EncryptedWebData(library: library) : nil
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
            for await state in session.states { await self?.show(state) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    private func show(_ state: LibrarySession.State) async {
        switch state {
        case .running(let transport):
            guard browser == nil else { return }
            if let webData, !hasRestoredWebData {
                await webData.restore()
                hasRestoredWebData = true
            }
            let browser = BrowserViewController(
                transport: transport,
                store: webData?.store ?? WKWebsiteDataStore(forIdentifier: library.copyIdentifier),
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
        if let directory = session.logDirectory {
            NSWorkspace.shared.open(directory)
            return
        }
        let logs = logs ?? TextWindowController(title: "Logs of \(window?.title ?? "")")
        self.logs = logs
        logs.showWindow(nil)
        Task { logs.text = await session.logText() }
    }

    /// Only before the page was loaded there is nothing to save.
    func saveWebData() async {
        guard hasRestoredWebData else { return }
        do {
            try await webData?.save()
        } catch {
            NSLog("web data could not be saved: %@", "\(error)")
        }
    }

    var shownLogs: String? { logs?.text }

    // MARK: Closing

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task {
            guard let document = document as? LibraryDocument else { return }
            await document.shutDown()
            observation?.cancel()
            logs?.close()
            document.close()
        }
        return false
    }
}

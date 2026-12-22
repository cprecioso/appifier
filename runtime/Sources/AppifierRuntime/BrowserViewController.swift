import AppKit
import AppifierCore
import WebKit

/// The app's page, and only that page: other sites open in the default browser.
@MainActor
final class BrowserViewController: NSViewController {
    let webView: WKWebView
    private let home: URL
    private let downloadsDirectory: URL
    /// Windows the page opened, such as previews and print views.
    private var popups: [NSWindow] = []
    private(set) var downloads: [WKDownload: URL] = [:]
    /// Where finished downloads went, newest last.
    private(set) var finishedDownloads: [URL] = []

    convenience init(transport: any FrontendTransport, storeIdentifier: UUID, downloadsDirectory: URL, isInspectable: Bool) {
        // Every document has its own cookies and storage.
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifier)
        transport.configure(store)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        self.init(configuration: configuration, home: transport.url, downloadsDirectory: downloadsDirectory)
        webView.isInspectable = isInspectable
        webView.load(URLRequest(url: home))
    }

    private init(configuration: WKWebViewConfiguration, home: URL, downloadsDirectory: URL) {
        self.home = home
        self.downloadsDirectory = downloadsDirectory
        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 700), configuration: configuration)
        super.init(nibName: nil, bundle: nil)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() { view = webView }

    override func viewDidAppear() {
        super.viewDidAppear()
        view.window?.makeFirstResponder(webView)
    }

    /// Stops using the page before the services behind it go away.
    func close() {
        for window in popups { window.close() }
        popups = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    private func isOwnPage(_ url: URL) -> Bool { url.host() == home.host() }

    // MARK: Menu

    @objc func printPage(_ sender: Any?) {
        guard let window = view.window else { return }
        let operation = webView.printOperation(with: .shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    @objc func zoomIn(_ sender: Any?) { webView.pageZoom = min(webView.pageZoom * 1.1, 3) }
    @objc func zoomOut(_ sender: Any?) { webView.pageZoom = max(webView.pageZoom / 1.1, 0.4) }
    @objc func resetZoom(_ sender: Any?) { webView.pageZoom = 1 }
}

// MARK: - Navigation

extension BrowserViewController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if action.shouldPerformDownload { return .download }
        // Frames inside the page can only reach the page's own host anyway.
        let isWholePage = action.targetFrame?.isMainFrame ?? true
        guard isWholePage, let scheme = url.scheme, !["about", "blob", "data"].contains(scheme), !isOwnPage(url) else { return .allow }
        if ["http", "https", "mailto", "tel"].contains(scheme) { NSWorkspace.shared.open(url) }
        return .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        response.canShowMIMEType ? .allow : .download
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { download.delegate = self }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
}

// MARK: - Downloads

extension BrowserViewController: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let url = await Self.unusedURL(in: downloadsDirectory, name: suggestedFilename)
        downloads[download] = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = downloads.removeValue(forKey: download) else { return }
        finishedDownloads.append(url)
        // Makes the Downloads folder in the Dock bounce, as browsers do.
        DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: url.path(percentEncoded: false))
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        downloads.removeValue(forKey: download)
        presentError(UserFacingError("The download failed.", detail: error.localizedDescription))
    }

    /// Not on the main thread: macOS asks the user before it lets an app look in
    /// the Downloads folder, and blocks the caller until they answer.
    @concurrent private nonisolated static func unusedURL(in directory: URL, name: String) async -> URL {
        let base = URL(filePath: name)
        var candidate = directory.appending(path: name)
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
            let suffix = base.pathExtension.isEmpty ? "" : ".\(base.pathExtension)"
            candidate = directory.appending(path: "\(base.deletingPathExtension().lastPathComponent) \(number)\(suffix)")
            number += 1
        }
        return candidate
    }
}

// MARK: - What pages ask of a browser

extension BrowserViewController: WKUIDelegate {
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        guard let window = view.window else { return nil }
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = action.request.url, let scheme = url.scheme, scheme.hasPrefix("http"), !isOwnPage(url) {
            NSWorkspace.shared.open(url)
            return nil
        }
        let child = BrowserViewController(configuration: configuration, home: home, downloadsDirectory: downloadsDirectory)
        let window = NSWindow(contentViewController: child)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.title = view.window?.title ?? ""
        window.center()
        window.makeKeyAndOrderFront(nil)
        popups.append(window)
        return child.webView
    }

    func webViewDidClose(_ webView: WKWebView) { webView.window?.close() }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(message, buttons: ["OK"])
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await ask(message, buttons: ["OK", "Cancel"])
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        return await ask(prompt, buttons: ["OK", "Cancel"], accessory: field) ? field.stringValue : nil
    }

    private func ask(_ message: String, buttons: [String], accessory: NSView? = nil) async -> Bool {
        guard let window = view.window else { return false }
        let alert = NSAlert()
        alert.messageText = message
        alert.accessoryView = accessory
        for button in buttons { alert.addButton(withTitle: button) }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}

import AppifierCore
import SwiftUI
import WebKit

/// The app's page, and only that page: other sites open in the default browser.
///
/// SwiftUI's own `WebPage` cannot do what pages need here: open windows, choose
/// where downloads go, print, and zoom.
@Observable
final class Browser: NSObject {
    let webView: WKWebView
    private let home: URL
    /// Windows this page opened.
    private var popups: [UUID] = []
    private(set) var downloads: [WKDownload: URL] = [:]
    /// Where finished downloads went, newest last.
    private(set) var finishedDownloads: [URL] = []

    /// What the page is asking the user, and how to answer it.
    fileprivate(set) var question: Question?
    fileprivate(set) var fileRequest: FileRequest?
    /// Set by the view, because only views can open windows.
    var openPopup: (UUID) -> Void = { _ in }
    var closeWindow: () -> Void = {}

    struct Question {
        var text: String
        var canCancel = false
        /// Nil if it is not a question for text.
        var input: String?
        let answer: (String?) -> Void
    }

    struct FileRequest {
        let parameters: WKOpenPanelParameters
        let answer: ([URL]?) -> Void
    }

    convenience init(transport: any FrontendTransport, store: WKWebsiteDataStore) {
        transport.configure(store)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        self.init(configuration: configuration, home: transport.url)
        if Libraries.shared.environment.manifest.configuration.automation {
            webView.isInspectable = true
            AutomationServer.keepActive(webView)
        }
        webView.load(URLRequest(url: home))
    }

    private init(configuration: WKWebViewConfiguration, home: URL) {
        self.home = home
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    /// Stops using the page before the services behind it go away.
    func close() {
        for popup in popups {
            Libraries.shared.popups[popup]?.closeWindow()
            Libraries.shared.popups[popup] = nil
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        question?.answer(nil)
        fileRequest?.answer(nil)
    }

    private func isOwnPage(_ url: URL) -> Bool { url.host() == home.host() }

    // MARK: Menu

    func printPage() {
        guard let window = webView.window else { return }
        let operation = webView.printOperation(with: .shared)
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    func zoom(by factor: Double) { webView.pageZoom = min(max(webView.pageZoom * factor, 0.4), 3) }
}

// MARK: - Navigation

extension Browser: WKNavigationDelegate {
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

extension Browser: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let directory = Libraries.shared.environment.manifest.configuration.automation ? AutomationServer.downloadsDirectory : .downloadsDirectory
        let url = await Self.unusedURL(in: directory, name: suggestedFilename)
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
        Task { await Libraries.shared.tell(UserFacingError("The download failed.", detail: error.localizedDescription)) }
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

extension Browser: WKUIDelegate {
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = action.request.url, let scheme = url.scheme, scheme.hasPrefix("http"), !isOwnPage(url) {
            NSWorkspace.shared.open(url)
            return nil
        }
        let id = UUID(), popup = Browser(configuration: configuration, home: home)
        Libraries.shared.popups[id] = popup
        popups.append(id)
        openPopup(id)
        return popup.webView
    }

    func webViewDidClose(_ webView: WKWebView) { closeWindow() }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        await withCheckedContinuation { answer in
            fileRequest = FileRequest(parameters: parameters) { [weak self] urls in
                self?.fileRequest = nil
                answer.resume(returning: urls)
            }
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(message)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await ask(message, canCancel: true) != nil
    }

    func webView(
        _ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        await ask(prompt, canCancel: true, input: defaultText ?? "")
    }

    private func ask(_ text: String, canCancel: Bool = false, input: String? = nil) async -> String? {
        await withCheckedContinuation { answer in
            question = Question(text: text, canCancel: canCancel, input: input) { [weak self] text in
                self?.question = nil
                answer.resume(returning: text)
            }
        }
    }
}

// MARK: - Views

struct BrowserView: View {
    let browser: Browser
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        WebView(webView: browser.webView)
            .ignoresSafeArea()
            .onAppear { browser.openPopup = { openWindow(id: "popup", value: $0) } }
            .alert(browser.question?.text ?? "", isPresented: .constant(browser.question != nil)) {
                if browser.question?.input != nil { TextField("", text: input) }
                Button("OK") { browser.question?.answer(browser.question?.input ?? "") }
                if browser.question?.canCancel == true { Button("Cancel", role: .cancel) { browser.question?.answer(nil) } }
            }
            .fileImporter(
                isPresented: .constant(browser.fileRequest != nil),
                allowedContentTypes: browser.fileRequest?.parameters.allowsDirectories == true ? [.item, .folder] : [.item],
                allowsMultipleSelection: browser.fileRequest?.parameters.allowsMultipleSelection == true
            ) {
                browser.fileRequest?.answer(try? $0.get())
            } onCancellation: {
                browser.fileRequest?.answer(nil)
            }
    }

    private var input: Binding<String> {
        Binding { browser.question?.input ?? "" } set: { browser.question?.input = $0 }
    }

    private struct WebView: NSViewRepresentable {
        let webView: WKWebView

        func makeNSView(context: Context) -> WKWebView {
            // Typing goes to the page, without a click first.
            Task { webView.window?.makeFirstResponder(webView) }
            return webView
        }

        func updateNSView(_ view: WKWebView, context: Context) {}
    }
}

/// A window that a page opened.
struct PopupView: View {
    let id: UUID
    let browser: Browser
    @Environment(\.appearsActive) private var isActive
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        BrowserView(browser: browser)
            .navigationTitle(browser.webView.title.flatMap { $0.isEmpty ? nil : $0 } ?? Libraries.shared.app.name)
            .onChange(of: isActive, initial: true) { Libraries.shared.frontPopup.follow(browser, isActive) }
            .onAppear { browser.closeWindow = { dismiss() } }
            .onDisappear {
                browser.close()
                Libraries.shared.popups[id] = nil
            }
    }
}

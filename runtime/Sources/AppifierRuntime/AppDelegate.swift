import AppKit
import AppifierCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let environment: AppEnvironment
    private var welcome: WelcomeWindowController?
    private var terminationSignal: (any DispatchSourceSignal)?
    private var automation: AutomationServer?

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    private var documents: [LibraryDocument] {
        NSDocumentController.shared.documents.compactMap { $0 as? LibraryDocument }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOnTerminationSignal()
        if environment.manifest.automation {
            automation = AutomationServer()
        }
    }

    // MARK: Opening

    /// Called when the app is started or clicked in the Dock without a document.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        // With a control script in charge, wait for its instructions.
        if automation != nil || environment.manifest.automation { return true }
        if let recent = NSDocumentController.shared.recentDocumentURLs.first, (try? recent.checkResourceIsReachable()) == true {
            open(recent)
        } else {
            showWelcome()
        }
        return true
    }

    /// Called for documents that are opened in Finder.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { open(url) }
    }

    private func open(_ url: URL) {
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { [weak self] _, _, error in
            guard let error else { return }
            NSApp.presentError(error)
            // Do not leave the user with an app without windows.
            if self?.documents.isEmpty == true { self?.showWelcome() }
        }
    }

    func showWelcome() {
        let controller = welcome ?? WelcomeWindowController(environment: environment)
        welcome = controller
        controller.showWindow(nil)
        NSApp.activate()
    }

    func closeWelcome() {
        welcome?.close()
        welcome = nil
    }

    func application(_ application: NSApplication, willPresentError error: any Error) -> any Error {
        automation?.record(alert: error as NSError)
        return error
    }

    // MARK: Quitting

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !environment.manifest.automation }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let open = documents
        guard !open.isEmpty else { return .terminateNow }
        Task {
            await withTaskGroup(of: Void.self) { group in
                for document in open { group.addTask { await document.shutDown() } }
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// `kill` and some system tools ask politely with SIGTERM. Databases should
    /// get the same clean shutdown then.
    private func quitOnTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            // Not directly: terminateLater waits in a nested run loop, which would
            // block the main queue and with it the shutdown it waits for.
            RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        }
        source.resume()
        terminationSignal = source
    }
}

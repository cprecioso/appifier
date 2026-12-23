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
            // Nobody is there to answer the dialogs of macOS.
            LibraryPackage.neverAskForKeychainAccess()
        }
    }

    // MARK: Opening

    /// Called when the app is started or clicked in the Dock without a document.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        // Checks have to start the same way every time.
        if !environment.manifest.automation || ProcessInfo.processInfo.environment["APPIFIER_REOPEN"] != nil, let recent = NSDocumentController.shared.recentDocumentURLs.first, (try? recent.checkResourceIsReachable()) == true,
            (try? LibraryPackage.checkLocation(recent)) != nil
        {
            open(recent)
        } else {
            showWelcome()
        }
        return true
    }

    private func open(_ url: URL) {
        NSDocumentController.shared.openDocument(withContentsOf: url, display: true) { _, _, error in
            if let error, !error.isCancellation { NSApp.presentError(error) }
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
        // macOS does not show those.
        if !error.isCancellation { record(error) }
        return error
    }

    func record(_ error: any Error) { automation?.record(alert: error as NSError) }

    // MARK: Quitting

    private var controller: LibraryDocumentController? { NSDocumentController.shared as? LibraryDocumentController }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // macOS asks a moment after a password dialog has closed, too. By then there
        // can be a new window.
        controller?.isBusy != true && !sender.windows.contains { $0.isVisible && $0.canBecomeMain }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let open = documents
        guard !open.isEmpty || controller?.isBusy == true else { return .terminateNow }
        Task {
            await controller?.cancelCreation()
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

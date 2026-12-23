import AppKit
import AppifierCore

/// An open document. It owns the running services.
@objc(LibraryDocument)
@MainActor
final class LibraryDocument: NSDocument {
    private(set) var session: LibrarySession?
    private(set) var library: LibraryPackage?
    var windowController: LibraryWindowController? { windowControllers.first as? LibraryWindowController }

    private var environment: AppEnvironment? {
        (NSDocumentController.shared as? LibraryDocumentController)?.environment
    }

    nonisolated override class var autosavesInPlace: Bool { false }
    override var isDocumentEdited: Bool { false }

    nonisolated override func read(from url: URL, ofType typeName: String) throws {
        // Documents are read on the main thread unless they opt out.
        try MainActor.assumeIsolated {
            guard let environment else { return }
            let library = try LibraryPackage.open(
                at: url, manifest: environment.manifest, key: (NSDocumentController.shared as? LibraryDocumentController)?.takeKey(for: url))
            self.library = library
            session = LibrarySession(library: library, resources: environment.resources, paths: environment.paths, images: environment.images)
        }
    }

    override func makeWindowControllers() {
        guard let session, let library, let environment else { return }
        addWindowController(LibraryWindowController(session: session, library: library, manifest: environment.manifest))
        Task { await session.start() }
    }

    override func showWindows() {
        super.showWindows()
        // Only now, because the app quits when its last window closes.
        (NSApp.delegate as? AppDelegate)?.closeWelcome()
        if let library, library.isEncrypted, !library.hasKeyFile {
            askForNewPassword(
                title: "The password of “\(displayName ?? "")” no longer works.",
                message: "Its key file is damaged. This Mac can still open the library, so set a password again now.")
        }
    }

    // MARK: Password

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(changePassword(_:)) { return library?.isEncrypted == true && windowForSheet?.attachedSheet == nil }
        return super.validateUserInterfaceItem(item)
    }

    @objc func changePassword(_ sender: Any?) {
        askForNewPassword(
            title: "Choose a new password for “\(displayName ?? "")”.", message: "Copies and backups you made before keep the old password.")
    }

    private func askForNewPassword(title: String, message: String) {
        guard let library, let window = windowForSheet else { return }
        let dialog = PasswordDialog(.new, title: title, message: message, button: "Change Password")
        Task { _ = await dialog.run(over: window) { try await library.changePassword(to: $0) } }
    }

    // MARK: Closing

    /// Stops the services and lets go of the file. The window stays, to show it.
    func shutDown() async {
        await windowController?.saveWebData()
        await session?.stop()
        session = nil
        library = nil
    }
}

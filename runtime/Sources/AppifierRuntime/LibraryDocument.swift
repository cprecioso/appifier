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
        Task { await watchPlace() }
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

    // MARK: Moving

    /// macOS tells documents that they were moved, but not in all cases, and not where
    /// they cannot stay open.
    private func watchPlace() async {
        while let library, closing == nil {
            if library.url == nil { return await closeSafely() }
            follow(library)
            do {
                try library.checkPlace()
            } catch {
                return await closeSafely(because: error)
            }
            try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(500))
        }
    }

    private var lastPlace: URL?

    private func follow(_ library: LibraryPackage) {
        guard let place = library.url, place != lastPlace else { return }
        if !library.isAt(fileURL) { fileURL = place }
        // The list of recent documents only notices by itself where one was opened.
        if lastPlace != nil { NSDocumentController.shared.noteNewRecentDocumentURL(place) }
        lastPlace = place
    }

    // MARK: Closing

    private var closing: Task<Void, Never>?

    func closeSafely(because reason: (any Error)? = nil) async {
        await shutDown(because: reason)
        windowController?.stop()
        close()
    }

    /// Stops the services and lets go of the file. The window stays, to show it.
    func shutDown(because reason: (any Error)? = nil) async {
        let task = closing ?? Task {
            if let library { follow(library) }
            await windowController?.saveWebData()
            await session?.stop()
            if let library, library.url == nil {
                await recover(library)
            } else if let reason {
                _ = await tell(reason)
            }
            session = nil
            library = nil
        }
        closing = task
        await task.value
    }

    /// The document was deleted while it was open. When Finder moves something to
    /// another disk, it copies it and deletes the original, so what happened in the
    /// meantime is only here.
    private func recover(_ library: LibraryPackage) async {
        while true {
            do {
                let name = lastPlace?.deletingPathExtension().lastPathComponent ?? "The library"
                let url = try await library.recover()
                await windowController?.saveWebData()
                let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path(percentEncoded: false))
                _ = await tell(UserFacingError(
                    "“\(name)” was deleted or moved to another disk while it was open.",
                    detail: "Everything in it is now in “\(url.deletingPathExtension().lastPathComponent)” in the folder “\(folder)”. "
                        + "If you moved it, use that one: the copy on the other disk can be incomplete. If you deleted it, delete that one too."))
                return
            } catch {
                guard await tell(error, buttons: ["Try Again", "Discard Library"]) else { return }
            }
        }
    }

    /// Returns whether the user chose the first button.
    private func tell(_ error: any Error, buttons: [String] = ["OK"]) async -> Bool {
        guard let window = windowController?.window else { return false }
        (NSApp.delegate as? AppDelegate)?.record(error)
        if window.attachedSheet != nil { PasswordDialog.current?.cancel.performClick(nil) }
        let alert = NSAlert(error: error)
        for button in buttons { alert.addButton(withTitle: button) }
        window.deminiaturize(nil)
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}

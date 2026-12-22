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
            let library = try LibraryPackage.open(at: url, manifest: environment.manifest)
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
    }

    /// Stops the services and lets go of the file. The window stays, to show it.
    func shutDown() async {
        await session?.stop()
        session = nil
        library = nil
    }
}

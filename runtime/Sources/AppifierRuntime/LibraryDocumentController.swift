import AppKit
import AppifierCore
import UniformTypeIdentifiers

/// Creates documents. A document has to exist on disk before its services can
/// run, so "New" asks for a location first instead of opening an untitled one.
@MainActor
final class LibraryDocumentController: NSDocumentController {
    let environment: AppEnvironment

    init(environment: AppEnvironment) {
        self.environment = environment
        super.init()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: Type
    // The app has one type of document. Another app may have registered the same
    // file extension under its own type, and macOS then reports that one.

    private var typeIdentifier: String { "\(environment.manifest.app.identifier).document" }

    private var contentTypes: [UTType] {
        [UTType(typeIdentifier), UTType(filenameExtension: environment.manifest.app.documentExtension, conformingTo: .package)].compactMap(\.self)
    }

    override func typeForContents(of url: URL) throws -> String {
        guard url.pathExtension.lowercased() == environment.manifest.app.documentExtension.lowercased() else {
            return try super.typeForContents(of: url)
        }
        return typeIdentifier
    }

    override func beginOpenPanel(_ openPanel: NSOpenPanel, forTypes inTypes: [String]?) async -> Int {
        openPanel.allowedContentTypes = contentTypes
        openPanel.allowsMultipleSelection = false
        return await openPanel.begin().rawValue
    }

    // MARK: New

    /// From the run loop, and not while a click is still being handled: SwiftUI
    /// draws nothing new until its button is done, and the dialog runs until the
    /// user is done. What we add to it would stay blank.
    override func newDocument(_ sender: Any?) {
        guard panel == nil else { return }
        RunLoop.main.perform { MainActor.assumeIsolated { self.askForNewLibrary() } }
    }

    private func askForNewLibrary() {
        guard panel == nil else { return }
        let app = environment.manifest.app
        let panel = NSSavePanel()
        panel.title = "New \(app.documentTypeName)"
        panel.message = "Everything you keep in \(app.name) is stored in this one file."
        panel.prompt = "Create"
        panel.nameFieldStringValue = app.documentTypeName
        panel.directoryURL = .documentsDirectory
        if let type = UTType(typeIdentifier) { panel.allowedContentTypes = [type] }
        let options = environment.manifest.encryption == .never ? nil : EncryptionOptionsView(isRequired: environment.manifest.encryption == .always)
        panel.accessoryView = options
        panel.delegate = options
        self.panel = panel
        automatedURL = nil
        defer { self.panel = nil }
        while true {
            guard panel.runModal() == .OK, let url = automatedURL ?? panel.url else { return }
            do {
                let password = try options?.password()
                Task {
                    do {
                        try await createLibrary(at: url, password: password)
                    } catch {
                        if !error.isCancellation { presentError(error) }
                    }
                }
                return
            } catch {
                // The dialog has checked this already. Should that ever change, ask again.
                presentError(error)
            }
        }
    }

    /// The dialog for a new document while it is open.
    private(set) var panel: NSSavePanel?
    /// For automated tests only, which cannot choose a place in the dialog.
    var automatedURL: URL?
    private var creation: Task<(key: LibraryKey?, isRemembered: Bool), any Error>?

    func createLibrary(at url: URL, password: String?) async throws {
        busyCount += 1
        defer { busyCount -= 1 }
        let progress = password.map { _ in ProgressWindowController(appName: environment.manifest.app.name) }
        progress?.showWindow(nil)
        defer { progress?.close() }
        let environment = environment
        let creation = Task {
            try await LibrarySession.createLibrary(
                at: url, password: password, resources: environment.resources, paths: environment.paths, images: environment.images
            ) { state in
                Task { @MainActor in progress?.show(state) }
            }
        }
        self.creation = creation
        defer { self.creation = nil }
        let (key, isRemembered) = try await creation.value
        if creation.isCancelled { throw CancellationError() }
        if let key { keys[url] = key }
        let (document, _) = try await openDocument(withContentsOf: url, display: true)
        if key != nil, !isRemembered { sayNotRemembered(document) }
    }

    /// Lets go of a document that is being made, so that no half of it stays behind.
    func cancelCreation() async {
        creation?.cancel()
        _ = try? await creation?.value
    }

    // MARK: Open

    /// Keys of documents that are about to open.
    private var keys: [URL: LibraryKey] = [:]
    private var unlocking: Set<URL> = []
    private var busyCount = 0
    /// Whether a document is about to appear, although there may be no window yet.
    var isBusy: Bool { busyCount > 0 }

    func takeKey(for url: URL) -> LibraryKey? { keys.removeValue(forKey: url) }

    /// Finds the key of an encrypted document first, because reading a document
    /// cannot wait for the user.
    override func openDocument(
        withContentsOf url: URL, display displayDocument: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void
    ) {
        guard document(for: url) == nil, keys[url] == nil else {
            return super.openDocument(withContentsOf: url, display: displayDocument, completionHandler: completionHandler)
        }
        guard unlocking.insert(url).inserted else {
            NSApp.activate()
            return completionHandler(nil, false, CocoaError(.userCancelled))
        }
        busyCount += 1
        let finish = { [self] (document: NSDocument?, wasOpen: Bool, error: (any Error)?) in
            unlocking.remove(url)
            keys[url] = nil
            // Do not leave the user with an app without windows.
            if document == nil, documents.isEmpty { (NSApp.delegate as? AppDelegate)?.showWelcome() }
            completionHandler(document, wasOpen, error)
            busyCount -= 1
        }
        Task {
            do {
                let (current, isRemembered) = try await unlock(url)
                openUnlocked(current, display: displayDocument) { [self] document, wasOpen, error in
                    keys[current] = nil
                    finish(document, wasOpen, error)
                    if let document, !isRemembered { sayNotRemembered(document) }
                }
            } catch {
                finish(nil, false, error)
            }
        }
    }

    private func openUnlocked(_ url: URL, display: Bool, completionHandler: @escaping (NSDocument?, Bool, (any Error)?) -> Void) {
        super.openDocument(withContentsOf: url, display: display, completionHandler: completionHandler)
    }

    /// Returns where the document is now, because it can be moved while the dialog is
    /// open, and false when macOS did not let the app save the key for next time.
    private func unlock(_ url: URL) async throws -> (URL, Bool) {
        guard let lock = try LibraryPackage.Lock(url: url, manifest: environment.manifest) else { return (url, true) }
        if case .found(let key) = await lock.findKey() {
            keys[url] = key
            return (url, true)
        }
        let dialog = PasswordDialog(
            .existing, title: "Enter the password for “\(lock.name)”.", message: "This Mac will remember it.", button: "Open")
        let isOpen = await dialog.run { [self] password in keys[url] = try await lock.key(password: password) }
        guard isOpen, let key = keys[url] else { throw CocoaError(.userCancelled) }
        let isRemembered = await lock.remember(key), current = lock.isAt(url) ? url : lock.url ?? url
        keys[url] = nil
        keys[current] = key
        return (current, isRemembered)
    }

    private func sayNotRemembered(_ document: NSDocument) {
        guard let window = document.windowControllers.first?.window else { return }
        let alert = NSAlert()
        alert.messageText = "This Mac could not save the key of this library."
        alert.informativeText = "It will ask for the password again next time."
        alert.beginSheetModal(for: window)
    }

    /// The app cannot do anything else while a document is unsaved, because
    /// services write to it all the time. There is nothing to save by hand.
    override var hasEditedDocuments: Bool { false }
}

extension Error {
    /// Whether this only says that the user changed their mind.
    var isCancellation: Bool { self is CancellationError || (self as? CocoaError)?.code == .userCancelled }
}

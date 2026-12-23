import AppifierCore
import SwiftUI

/// A library in a window, from opening to closing. It owns the running services.
@Observable
final class Library: Identifiable {
    enum Phase {
        case opening
        /// Waits for the password.
        case locked(LibraryPackage.Lock)
        case started(LibrarySession.State)
        case failed(UserFacingError)
        case closed
    }

    let id = UUID()
    /// SwiftUI keeps it up to date when the library is moved.
    var url: URL?
    private(set) var phase = Phase.opening
    private(set) var package: LibraryPackage?
    private(set) var session: LibrarySession?
    private(set) var browser: Browser?

    init(url: URL?) { self.url = url }

    private var libraries: Libraries { .shared }
    /// What macOS knows about it. SwiftUI makes it.
    var document: NSDocument? { NSDocumentController.shared.documents.first { $0.fileURL == url } }
    private var manifest: Manifest { libraries.environment.manifest }

    // MARK: Opening

    func open() async {
        guard let url, session == nil, !isClosing else { return }
        if !libraries.open.contains(where: { $0 === self }) { libraries.add(self) }
        // What people type in the page can be undone, but is no edit of a document
        // that macOS would have to save. Windows have an undo manager of their own.
        document?.hasUndoManager = false
        phase = .opening
        await libraries.waitUntilClosed(url)
        do {
            var key = libraries.takeNewKey(for: url)
            if key != nil {
                sayNotRemembered()
            } else if let lock = try LibraryPackage.Lock(url: url, manifest: manifest) {
                guard case .found(let found) = await lock.findKey() else {
                    if !isClosing { phase = .locked(lock) }
                    return
                }
                key = found
            }
            try start(key: key)
        } catch {
            phase = .failed(UserFacingError("“\(name)” could not be opened.", cause: error))
        }
    }

    /// Throws while the password is not right.
    func unlock(_ lock: LibraryPackage.Lock, password: String) async throws {
        let key = try await lock.key(password: password)
        if await !lock.remember(key) { sayNotRemembered() }
        do {
            try start(key: key)
        } catch {
            phase = .failed(UserFacingError("“\(name)” could not be opened.", cause: error))
        }
    }

    private func start(key: LibraryKey?) throws {
        guard let url, !isClosing else { return }
        let package = try LibraryPackage.open(at: url, manifest: manifest, key: key)
        let session = LibrarySession(library: package, resources: libraries.environment, paths: libraries.paths, images: libraries.images)
        (self.package, self.session) = (package, session)
        webData = package.isEncrypted ? EncryptedWebData(library: package) : nil
        if package.isEncrypted, !package.hasKeyFile { newPasswordReason = .keyFileIsDamaged }
        Task {
            for await state in session.states {
                await show(state)
                if case .stopped = state { break }
            }
        }
        Task { await session.start() }
        Task { await watchPlace(of: package) }
    }

    private func show(_ state: LibrarySession.State) async {
        if case .running(let transport) = state {
            guard browser == nil, let package else { return }
            if let webData, !hasRestoredWebData {
                await webData.restore()
                hasRestoredWebData = true
            }
            browser = Browser(transport: transport, store: webData?.store ?? .init(forIdentifier: package.copyIdentifier))
        } else {
            browser?.close()
            browser = nil
        }
        phase = .started(state)
    }

    private var name: String { url?.deletingPathExtension().lastPathComponent ?? "The library" }

    // MARK: Password

    enum NewPasswordReason { case wanted, keyFileIsDamaged }
    /// Set while the app asks for a new password.
    var newPasswordReason: NewPasswordReason?

    private func sayNotRemembered() {
        Task { await libraries.tell(UserFacingError("This Mac could not save the key of this library.", detail: "It will ask for the password again next time.")) }
    }

    // MARK: Web data and logs

    /// Nil if the library is not encrypted. It survives a restart of the services.
    private var webData: EncryptedWebData?
    /// Before the page was loaded there is nothing to save.
    private var hasRestoredWebData = false
    /// For automated tests only.
    var shownLogs = ""

    private func saveWebData() async {
        guard hasRestoredWebData else { return }
        do {
            try await webData?.save()
        } catch {
            NSLog("web data could not be saved: %@", "\(error)")
        }
    }

    /// Encrypted libraries have no log files on the Mac.
    func showLogs() {
        if let directory = session?.logDirectory { NSWorkspace.shared.open(directory) } else { openLogs() }
    }

    /// Set by the view, because only views can open windows.
    var openLogs: () -> Void = {}

    // MARK: Moving

    /// SwiftUI follows moves, but does not notice when a library is deleted, or is
    /// moved to a place where it cannot stay open.
    private func watchPlace(of package: LibraryPackage) async {
        while !isClosing {
            guard let place = package.url else { return await close() }
            // A move in the very moment of opening gets past SwiftUI.
            if !package.isAt(url), let document {
                document.fileURL = place
                NSDocumentController.shared.noteNewRecentDocumentURL(place)
            }
            do {
                try package.checkPlace()
            } catch {
                return await close(because: UserFacingError("The library cannot stay open.", cause: error))
            }
            try? await Task.sleep(for: .seconds(1), tolerance: .milliseconds(500))
        }
    }

    // MARK: Closing

    private var closing: Task<Void, Never>?
    var isClosing: Bool { closing != nil }

    /// Stops the services, and lets go of the library. Safe to call again.
    func close(because reason: UserFacingError? = nil) async {
        let task = closing ?? Task {
            newPasswordReason = nil  // A window with a sheet does not close.
            await saveWebData()
            await session?.stop()
            if let package, package.url == nil {
                await recover(package)
            } else if let reason {
                await libraries.tell(reason)
            }
            (session, package) = (nil, nil)
            phase = .closed
            libraries.remove(self)
        }
        closing = task
        await task.value
    }

    /// The library was deleted while it was open. When Finder moves something to
    /// another disk, it copies it and deletes the original, so what happened in the
    /// meantime is only here.
    private func recover(_ package: LibraryPackage) async {
        while true {
            do {
                let url = try await package.recover()
                await saveWebData()
                let folder = FileManager.default.displayName(atPath: url.deletingLastPathComponent().path(percentEncoded: false))
                await libraries.tell(UserFacingError(
                    "“\(name)” was deleted or moved to another disk while it was open.",
                    detail: "Everything in it is now in “\(url.deletingPathExtension().lastPathComponent)” in the folder “\(folder)”. "
                        + "If you moved it, use that one: the copy on the other disk can be incomplete. If you deleted it, delete that one too."))
                return
            } catch {
                let error = UserFacingError("“\(name)” could not be saved.", cause: error)
                guard await libraries.tell(error, buttons: ["Try Again", "Discard Library"]) == "Try Again" else { return }
            }
        }
    }
}

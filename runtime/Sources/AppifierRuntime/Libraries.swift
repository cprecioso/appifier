import AppifierCore
import SwiftUI

/// All open libraries, and what they share.
@Observable
final class Libraries {
    /// Set before anything else happens.
    static var configuration: AppConfiguration?

    static let shared: Libraries = {
        do {
            return try Libraries()
        } catch {
            NSAlert(error: UserFacingError("The app is damaged.", cause: error)).runModal()
            exit(1)
        }
    }()

    let environment: AppResources
    let paths: AppPaths
    let images: ImageLibrary
    var app: Manifest.App { environment.manifest.app }

    /// Also those that are still shutting down.
    private(set) var open: [Library] = []
    /// Windows that pages opened, such as previews and print views.
    var popups: [UUID: Browser] = [:]

    /// What is in the window in front, for the menus. A shortcut has to see the current value,
    /// and SwiftUI only passes its focused values on when someone opens the menu.
    var frontLibrary: Library?
    var frontPopup: Browser?

    private init() throws {
        signal(SIGPIPE, SIG_IGN)
        guard let configuration = Self.configuration else { throw CocoaError(.featureUnsupported) }
        environment = try AppResources(configuration: configuration, bundle: .main)
        paths = AppPaths(app: environment.manifest.app)
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        // Images are large and can be downloaded again.
        var support = paths.support
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? support.setResourceValues(values)
        images = try ImageLibrary(directory: paths.support.appending(path: "images"))
    }

    /// The one to open when the app starts without a document. SwiftUI has to be
    /// ready first, because it brings its own document controller.
    var lastLibrary: URL? {
        // Checks have to start the same way every time.
        guard !environment.manifest.configuration.automation || ProcessInfo.processInfo.environment["APPIFIER_REOPEN"] != nil,
            let last = NSDocumentController.shared.recentDocumentURLs.first, (try? last.checkResourceIsReachable()) == true,
            (try? LibraryPackage.checkLocation(last)) != nil
        else { return nil }
        return last
    }

    // MARK: Open and closed

    func add(_ library: Library) { open.append(library) }
    func remove(_ library: Library) { open.removeAll { $0 === library } }

    /// A library that was just closed needs a moment until it can open again.
    func waitUntilClosed(_ url: URL) async {
        for library in open where library.isClosing && library.url == url { await library.close() }
    }

    var isBusy: Bool { isCreating || !open.isEmpty }

    func closeAll() async {
        creation?.cancel()
        _ = try? await creation?.value
        await withTaskGroup(of: Void.self) { group in
            for library in open { group.addTask { await library.close() } }
        }
    }

    // MARK: New

    private(set) var panel: NewLibraryPanel?
    private var creation: Task<(key: LibraryKey?, isRemembered: Bool), any Error>?
    /// Shown in the welcome window, because encrypting takes a few seconds.
    private(set) var creationState: LibrarySession.State?
    /// Keys that this Mac could not save, until the new library opens.
    private var newKeys: [URL: LibraryKey] = [:]

    var isCreating: Bool { creation != nil }
    func takeNewKey(for url: URL) -> LibraryKey? { newKeys.removeValue(forKey: url) }

    /// A library has to exist on disk before its services can run, so "New" asks
    /// for a place first instead of opening an untitled one.
    func askForNewLibrary() {
        guard panel == nil else { return }
        let panel = NewLibraryPanel(app: app, encryption: environment.manifest.configuration.encryption)
        self.panel = panel
        Task {
            let choice = await panel.run()
            self.panel = nil
            guard let (url, password) = choice else { return }
            do {
                try await create(at: url, password: password)
            } catch {
                if !(error is CancellationError) { await tell(UserFacingError("The library could not be created.", cause: error)) }
            }
        }
    }

    func create(at url: URL, password: String?) async throws {
        let creation = Task {
            try await LibrarySession.createLibrary(at: url, password: password, resources: environment, paths: paths, images: images) { state in
                Task { @MainActor in if self.isCreating { self.creationState = state } }
            }
        }
        self.creation = creation
        defer { (self.creation, creationState) = (nil, nil) }
        if password != nil { creationState = .starting(message: "Creating the library…", detail: "", fraction: nil) }
        let (key, isRemembered) = try await creation.value
        try Task.checkCancellation()
        if creation.isCancelled { throw CancellationError() }
        if !isRemembered { newKeys[url] = key }
        try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
    }

    // MARK: Messages

    struct Notice {
        let error: UserFacingError
        let buttons: [String]
        let answer: CheckedContinuation<String, Never>
    }

    private(set) var notice: Notice?

    /// Shows a message, and returns the button that the user chose.
    @discardableResult
    func tell(_ error: UserFacingError, buttons: [String] = ["OK"]) async -> String {
        while notice != nil { try? await Task.sleep(for: .milliseconds(100)) }
        AutomationServer.record(alert: error)
        return await withCheckedContinuation { notice = Notice(error: error, buttons: buttons, answer: $0) }
    }

    func answer(_ button: String) {
        notice?.answer.resume(returning: button)
        notice = nil
    }
}

extension Optional where Wrapped: AnyObject {
    /// Keeps the value of the window in front, whatever order windows change in.
    mutating func follow(_ value: Wrapped, _ isInFront: Bool) {
        if isInFront { self = value } else if self === value { self = nil }
    }
}

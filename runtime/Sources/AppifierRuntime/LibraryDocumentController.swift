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

    override func newDocument(_ sender: Any?) {
        let app = environment.manifest.app
        let panel = NSSavePanel()
        panel.title = "New \(app.documentTypeName)"
        panel.message = "Everything you keep in \(app.name) is stored in this one file."
        panel.prompt = "Create"
        panel.nameFieldStringValue = app.documentTypeName
        panel.directoryURL = .documentsDirectory
        if let type = UTType(typeIdentifier) { panel.allowedContentTypes = [type] }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await createLibrary(at: url)
            } catch {
                presentError(error)
            }
        }
    }

    func createLibrary(at url: URL) async throws {
        try LibraryPackage.create(at: url, resources: environment.resources)
        try await openDocument(withContentsOf: url, display: true)
    }

    /// The app cannot do anything else while a document is unsaved, because
    /// services write to it all the time. There is nothing to save by hand.
    override var hasEditedDocuments: Bool { false }
}

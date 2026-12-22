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

    override func newDocument(_ sender: Any?) {
        let app = environment.manifest.app
        let panel = NSSavePanel()
        panel.title = "New \(app.documentTypeName)"
        panel.message = "Everything you keep in \(app.name) is stored in this one file."
        panel.prompt = "Create"
        panel.nameFieldStringValue = app.documentTypeName
        panel.directoryURL = .documentsDirectory
        if let type = UTType("\(app.identifier).document") { panel.allowedContentTypes = [type] }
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

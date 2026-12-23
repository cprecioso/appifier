import AppifierCore
import SwiftUI

/// The dialog for a new library. SwiftUI's `fileExporter` cannot show anything of
/// ours in it, and here it has to ask for the password.
final class NewLibraryPanel: NSObject, NSOpenSavePanelDelegate {
    let panel = NSSavePanel()
    let options: NewLibraryOptions?

    init(app: Manifest.App, encryption: AppConfiguration.Encryption) {
        options = encryption == .never ? nil : NewLibraryOptions(isRequired: encryption == .always)
        super.init()
        panel.title = "New \(app.documentTypeName)"
        panel.message = "Everything you keep in \(app.name) is stored in this one file."
        panel.prompt = "Create"
        panel.nameFieldStringValue = app.documentTypeName
        panel.directoryURL = .documentsDirectory
        panel.allowedContentTypes = [LibraryFile.type]
        panel.delegate = self
        if let options {
            let view = NSHostingView(rootView: NewLibraryOptionsView(options: options) { [panel] size in
                // The dialog goes by the frame, not by constraints.
                panel.accessoryView?.setFrameSize(size)
            })
            view.setFrameSize(view.fittingSize)
            panel.accessoryView = view
        }
    }

    /// Nil if the user cancels.
    func run() async -> (url: URL, password: String?)? {
        let response = await withCheckedContinuation { continuation in
            self.continuation = continuation
            panel.begin { self.finish($0) }
        }
        guard response == .OK, let url = automatedURL ?? panel.url else { return nil }
        do { return (url, try options?.password()) } catch { return nil }
    }

    private var continuation: CheckedContinuation<NSApplication.ModalResponse, Never>?

    func finish(_ response: NSApplication.ModalResponse) {
        continuation?.resume(returning: response)
        continuation = nil
    }

    /// Keeps the dialog open, with everything in it, until the password is fine.
    func panel(_ sender: Any, validate url: URL) throws { _ = try options?.password() }

    /// For automated tests only, which cannot choose a place in the dialog.
    var automatedURL: URL?
}

@Observable
final class NewLibraryOptions {
    let isRequired: Bool
    var isEncrypted: Bool
    let fields = NewPassword()

    init(isRequired: Bool) { (self.isRequired, isEncrypted) = (isRequired, isRequired) }

    /// Nil when the library should not be encrypted.
    func password() throws -> String? { isEncrypted ? try fields.validated() : nil }
}

struct NewLibraryOptionsView: View {
    @Bindable var options: NewLibraryOptions
    let resize: (CGSize) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !options.isRequired { Toggle("Encrypt this library with a password", isOn: $options.isEncrypted) }
            if options.isEncrypted { NewPasswordFields(password: options.fields) }
        }
        .frame(width: NewPasswordFields.width, alignment: .leading)
        .padding(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { resize($0) }
    }
}

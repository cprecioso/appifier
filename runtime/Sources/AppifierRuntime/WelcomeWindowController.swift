import AppKit
import SwiftUI

/// Shown when the app starts and there is no document to open.
@MainActor
final class WelcomeWindowController: NSWindowController {
    init(environment: AppEnvironment) {
        let app = environment.manifest.app
        let window = NSWindow(contentViewController: NSHostingController(rootView: WelcomeView(appName: app.name, typeName: app.documentTypeName)))
        window.styleMask = [.titled, .closable]
        window.title = app.name
        window.isRestorable = false
        window.center()
        super.init(window: window)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not used") }
}

private struct WelcomeView: View {
    let appName: String
    let typeName: String

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            Text("Welcome to \(appName)").font(.title)
            Text("Everything you keep in \(appName) is stored in one file on this Mac.")
                .foregroundStyle(.secondary)
            Button("New \(typeName)…") { NSDocumentController.shared.newDocument(nil) }
                .keyboardShortcut(.defaultAction)
            Button("Open Existing…") { NSDocumentController.shared.openDocument(nil) }
        }
        .controlSize(.large)
        .padding(40)
        .frame(width: 460)
    }
}

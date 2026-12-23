import SwiftUI

/// Shown when the app starts and there is no library to open.
struct WelcomeView: View {
    private let libraries = Libraries.shared

    var body: some View {
        if let state = libraries.creationState {
            StatusView(state: state).frame(width: 460)
        } else {
            VStack(spacing: 14) {
                AppIcon()
                Text("Welcome to \(libraries.app.name)").font(.title)
                Text("Everything you keep in \(libraries.app.name) is stored in one file on this Mac.")
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("New \(libraries.app.documentTypeName)…") { libraries.askForNewLibrary() }
                    .keyboardShortcut(.defaultAction)
                Button("Open Existing…") { NSDocumentController.shared.openDocument(nil) }
            }
            .controlSize(.large)
            .padding(40)
            .frame(width: 460)
        }
    }
}

struct AppIcon: View {
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 96, height: 96).accessibilityHidden(true)
    }
}

// The generic app. The builder copies this program into every generated .app;
// everything that makes it a particular app is in Contents/Resources.
import AppKit
import AppifierCore

signal(SIGPIPE, SIG_IGN)

let application = NSApplication.shared
do {
    guard let directory = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
    let environment = try AppEnvironment(resources: AppResources(directory: directory))
    let delegate = AppDelegate(environment: environment)
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    application.mainMenu = MainMenu.make(appName: environment.manifest.app.name, canEncrypt: environment.manifest.encryption != .never)
    // The first document controller that is created becomes the shared one.
    _ = LibraryDocumentController(environment: environment)
    withExtendedLifetime(delegate) { application.run() }
} catch {
    NSAlert(error: UserFacingError("The app is damaged.", cause: error)).runModal()
    exit(1)
}

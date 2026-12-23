import AppifierCore
import SwiftUI
import UniformTypeIdentifiers

public typealias AppConfiguration = AppifierCore.AppConfiguration

/// The whole app. The project of an app only calls this, and has its `Info.plist`
/// and resources.
public enum AppifierApp {
    public static func run(_ configuration: AppConfiguration) {
        Libraries.configuration = configuration
        LibraryApp.main()
    }
}

struct LibraryApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var libraries = Libraries.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        let _ = delegate.showWelcome = { openWindow(id: "welcome") }
        Window(libraries.app.name, id: "welcome") { WelcomeView() }
            .windowResizability(.contentSize)
            .restorationBehavior(.disabled)
            .defaultLaunchBehavior(.suppressed)

        // Libraries are folders that services write to all the time, so there is
        // nothing to load or save. For documents that are only viewed, macOS still
        // does the rest: Finder, Open Recent, the title, and following moves.
        DocumentGroup(viewing: LibraryFile.self) { LibraryView(url: $0.fileURL) }
            .defaultSize(width: 1280, height: 860)
            .restorationBehavior(.disabled)
            .commands { MenuCommands() }

        WindowGroup(id: "popup", for: UUID.self) { id in
            if let id = id.wrappedValue, let browser = libraries.popups[id] { PopupView(id: id, browser: browser) }
        }
        .defaultSize(width: 1000, height: 700)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        WindowGroup("Logs", id: "logs", for: UUID.self) { id in
            if let library = libraries.open.first(where: { $0.id == id.wrappedValue }) { LogsView(library: library) }
        }
        .defaultSize(width: 900, height: 600)
        .restorationBehavior(.disabled)
        .commandsRemoved()

        // Not in a window, because the one it is about can be gone already.
        AlertScene(libraries.notice?.error.message ?? "", isPresented: .constant(libraries.notice != nil)) {
            ForEach(libraries.notice?.buttons ?? [], id: \.self) { title in
                Button(title) { libraries.answer(title) }
            }
        } message: {
            Text(libraries.notice?.error.detail ?? "")
        }
    }
}

/// Only tells SwiftUI which files are libraries. `Library` reads them.
nonisolated struct LibraryFile: FileDocument {
    static let type = UTType(exportedAs: "\(Bundle.main.bundleIdentifier ?? "").document", conformingTo: .package)
    /// Another app can have registered the same file extension. macOS then may
    /// report that type.
    static var readableContentTypes: [UTType] {
        [type] + UTType.types(tag: type.preferredFilenameExtension ?? "", tagClass: .filenameExtension, conformingTo: .package).filter { $0 != type }
    }

    init(configuration: ReadConfiguration) {}
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { throw CocoaError(.fileWriteNoPermission) }
}

struct MenuCommands: Commands {
    private var library: Library? { Libraries.shared.frontLibrary }
    private var browser: Browser? { Libraries.shared.frontPopup ?? library?.browser }

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Library…") { Libraries.shared.askForNewLibrary() }.keyboardShortcut("n")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Close") { NSApp.keyWindow?.performClose(nil) }.keyboardShortcut("w")
            Button("Show Logs") { library?.showLogs() }.disabled(library?.session == nil)
            if Libraries.shared.environment.manifest.configuration.encryption != .never {
                Button("Change Password…") { library?.newPasswordReason = .wanted }.disabled(library?.package?.isEncrypted != true)
            }
        }
        // SwiftUI only looks at `disabled` again when someone opens the menu, and ignores the shortcut until then.
        // So what has a shortcut is always enabled.
        CommandGroup(replacing: .printItem) {
            Button("Print…") { inPage { $0.printPage() } }.keyboardShortcut("p")
        }
        CommandGroup(before: .toolbar) {
            Button("Back") { inPage { $0.webView.goBack() } }.keyboardShortcut("[")
            Button("Forward") { inPage { $0.webView.goForward() } }.keyboardShortcut("]")
            Button("Reload Page") { inPage { $0.webView.reload() } }.keyboardShortcut("r")
            Divider()
            Button("Actual Size") { inPage { $0.webView.pageZoom = 1 } }.keyboardShortcut("0")
            Button("Zoom In") { inPage { $0.zoom(by: 1.1) } }.keyboardShortcut("+")
            Button("Zoom Out") { inPage { $0.zoom(by: 1 / 1.1) } }.keyboardShortcut("-")
            Divider()
        }
        CommandGroup(replacing: .help) {}
    }

    private func inPage(_ action: (Browser) -> Void) {
        if let browser { action(browser) } else { NSSound.beep() }
    }
}

/// What SwiftUI has no scenes or modifiers for.
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminationSignal: (any DispatchSourceSignal)?
    private var automation: AutomationServer?
    var showWelcome: () -> Void = {}

    func applicationDidFinishLaunching(_ notification: Notification) {
        quitOnTerminationSignal()
        // After a crash, disks of encrypted libraries can still be attached.
        Task { await LibrarySession.cleanUp(Libraries.shared.paths) }
        if Libraries.shared.environment.manifest.configuration.automation {
            automation = AutomationServer()
            // Nobody is there to answer the dialogs of macOS.
            LibraryPackage.neverAskForKeychainAccess()
        }
        // Not when the app starts because someone opened a library.
        guard notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool == true else { return }
        if let last = Libraries.shared.lastLibrary {
            NSDocumentController.shared.openDocument(withContentsOf: last, display: true) { _, _, _ in }
        } else {
            showWelcome()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !Libraries.shared.isCreating }

    /// Services get the time to shut down cleanly.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard Libraries.shared.isBusy else { return .terminateNow }
        Task {
            await Libraries.shared.closeAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// `kill` and some system tools ask politely with SIGTERM.
    private func quitOnTerminationSignal() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Task {
                // Before quitting, which macOS refuses while a window has a sheet.
                await Libraries.shared.closeAll()
                NSApp.terminate(nil)
            }
        }
        source.resume()
        terminationSignal = source
    }
}

import Foundation

/// Where one generated app keeps things outside its documents. Everything here
/// can be deleted while the app is closed; it is downloaded or made again.
package struct AppPaths: Sendable {
    /// Images, and scratch files of open documents.
    package let support: URL
    package let logs: URL

    package init(support: URL, logs: URL) {
        self.support = support
        self.logs = logs
    }

    package init(app: Manifest.App) {
        self.init(
            support: .applicationSupportDirectory.appending(path: app.identifier),
            logs: .libraryDirectory.appending(path: "Logs/\(app.name)")
        )
    }
}

/// The prebuilt files inside the app bundle.
package struct AppResources: Sendable {
    package let manifest: Manifest
    let kernel: URL
    let guestProgram: URL
    let diskFormatter: URL
    /// With an empty file system.
    let blankDisk: URL
    /// With nothing, for encrypted documents.
    let emptyDisk: URL

    package init(configuration: AppConfiguration, bundle: Bundle) throws {
        guard let directory = bundle.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        try self.init(app: Manifest.App(bundle: bundle), configuration: configuration, directory: directory)
    }

    init(app: Manifest.App, configuration: AppConfiguration, directory: URL) throws {
        let composition = try Data(contentsOf: directory.appending(path: configuration.services))
        manifest = try Manifest(app: app, configuration: configuration, composition: JSONDecoder().decode(Manifest.Composition.self, from: composition))
        kernel = directory.appending(path: "vmlinux")
        guestProgram = directory.appending(path: "appifier-guest")
        diskFormatter = directory.appending(path: "mke2fs")
        blankDisk = directory.appending(path: "blank.asif")
        emptyDisk = directory.appending(path: "empty.asif")
    }
}

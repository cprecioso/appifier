import AppifierCore
import Foundation

/// What all documents of the app share.
@MainActor
final class AppEnvironment {
    let resources: AppResources
    let paths: AppPaths
    let images: ImageLibrary

    var manifest: Manifest { resources.manifest }

    init(resources: AppResources) throws {
        self.resources = resources
        paths = AppPaths(app: resources.manifest.app)
        try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
        // Images are large and can be downloaded again.
        var support = paths.support
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? support.setResourceValues(values)
        images = try ImageLibrary(directory: paths.support.appending(path: "images"))
    }
}

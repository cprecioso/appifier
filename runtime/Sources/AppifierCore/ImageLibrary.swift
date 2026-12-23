import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import Synchronization

/// Both the registry and the runtime side of the framework have an `Image`.
typealias StoredImage = Containerization.Image

/// Downloads and unpacks the images an app needs, once.
///
/// Layers are fetched one by one into the store, so a download that is
/// interrupted continues where it stopped. After unpacking, they are deleted:
/// containers start from copy-on-write clones of the unpacked images.
package actor ImageLibrary {
    package struct Progress: Sendable {
        package enum Step: Sendable { case downloading, unpacking }
        package var step: Step
        /// The image being unpacked. Several are downloaded at a time.
        package var image: String?
        package var completedBytes: Int64 = 0
        package var totalBytes: Int64 = 0
    }

    struct Prepared: Sendable {
        /// The framework's guest system, ready to attach.
        let guestSystem: URL
        /// By reference.
        let images: [String: StoredImage]
        let snapshots: SnapshotManager
    }

    private let directory: URL
    private let content: LocalContentStore
    private let store: ImageStore
    private let snapshots: SnapshotManager

    package init(directory: URL) throws {
        self.directory = directory
        content = try LocalContentStore(path: directory.appending(path: "content"))
        store = try ImageStore(path: directory, contentStore: content)
        snapshots = try SnapshotManager(path: directory.appending(path: "snapshots"))
    }

    func prepare(_ manifest: Manifest, progress: @escaping @Sendable (Progress) -> Void) async throws -> Prepared {
        // Two copies of the app may start at the same time.
        let lock = try await FileLock.acquire(at: directory.appending(path: "prepare.lock"))
        defer { withExtendedLifetime(lock) {} }

        let guestImage = Self.guestImage(manifest), guestSystem = guestSystem(manifest)
        var missing: [Manifest.Image] = []
        for image in manifest.images where try await !isReady(image) { missing.append(image) }
        if !FileManager.default.fileExists(atPath: guestSystem.path(percentEncoded: false)) { missing.append(guestImage) }
        try await fetch(missing, manifest, progress: progress)

        var images: [String: StoredImage] = [:]
        for image in manifest.images { images[image.reference] = try await store.get(reference: image.reference) }
        try await deleteUnused(keeping: images, guestSystem: guestSystem, guestImage: guestImage)
        return Prepared(guestSystem: guestSystem, images: images, snapshots: snapshots)
    }

    /// Only the framework's guest system, which is enough to format a disk.
    func prepareGuestSystem(_ manifest: Manifest, progress: @escaping @Sendable (Progress) -> Void) async throws -> URL {
        let lock = try await FileLock.acquire(at: directory.appending(path: "prepare.lock"))
        defer { withExtendedLifetime(lock) {} }
        let guestSystem = guestSystem(manifest)
        if !FileManager.default.fileExists(atPath: guestSystem.path(percentEncoded: false)) {
            try await fetch([Self.guestImage(manifest)], manifest, progress: progress)
        }
        return guestSystem
    }

    private static func guestImage(_ manifest: Manifest) -> Manifest.Image { .init(reference: manifest.composition.initImage, source: "system files") }
    private func guestSystem(_ manifest: Manifest) -> URL { directory.appending(path: "system-\(manifest.composition.initImage.suffix(16)).ext4") }

    /// Downloads and unpacks images.
    private func fetch(_ missing: [Manifest.Image], _ manifest: Manifest, progress: @escaping @Sendable (Progress) -> Void) async throws {
        guard !missing.isEmpty else { return }
        let layers = try await download(missing, progress: progress)
        for image in missing {
            try Task.checkCancellation()
            progress(Progress(step: .unpacking, image: image.source))
            let stored = try await store.pull(reference: image.reference, platform: .current)
            if image.reference == manifest.composition.initImage {
                try await unpackGuestSystem(stored, to: guestSystem(manifest))
            } else {
                try await snapshots.unpack(stored)
            }
        }
        try await content.delete(digests: layers)
    }

    private func isReady(_ image: Manifest.Image) async throws -> Bool {
        guard let stored = try await store.getOrNil(reference: image.reference) else { return false }
        return try await snapshots.get(stored) != nil
    }

    private func unpackGuestSystem(_ image: StoredImage, to destination: URL) async throws {
        let partial = destination.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partial)
        _ = try await InitImage(image: image).initBlock(at: partial, for: .linuxArm)
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    /// Removes what an earlier version of the app used.
    private func deleteUnused(keeping images: [String: StoredImage], guestSystem: URL, guestImage: Manifest.Image) async throws {
        for stored in try await store.list() where images[stored.reference] == nil && stored.reference != guestImage.reference {
            try await store.delete(reference: stored.reference, performCleanup: true)
        }
        try await snapshots.delete(keeping: Array(images.values))
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where file.lastPathComponent.hasPrefix("system-") && file.lastPathComponent != guestSystem.lastPathComponent {
            try FileManager.default.removeItem(at: file)
        }
    }

    // MARK: Download

    private struct Layer: Sendable {
        let image: Manifest.Image
        let repository: String
        let descriptor: Descriptor
        let client: RegistryClient
    }

    /// Fetches the layers the store does not have. Returns the digests of all layers.
    private func download(_ images: [Manifest.Image], progress: @escaping @Sendable (Progress) -> Void) async throws -> [String] {
        progress(Progress(step: .downloading))
        var layers: [Layer] = []
        for image in images {
            layers += try await Self.explainingFailure(of: image) { try await Self.layers(of: image) }
        }
        var seen = Set<String>()
        layers = layers.filter { seen.insert($0.descriptor.digest).inserted }

        var missing: [Layer] = []
        for layer in layers {
            let stored: Content? = try await content.get(digest: layer.descriptor.digest)
            if stored == nil { missing.append(layer) }
        }
        let total = layers.reduce(0) { $0 + $1.descriptor.size }
        let toFetch = missing.reduce(0) { $0 + $1.descriptor.size }
        try checkSpace(forDownload: toFetch)

        let completed = Mutex(total - toFetch)
        let report: @Sendable (Int64) -> Void = { bytes in
            let current = completed.withLock { value in
                value += bytes
                return value
            }
            progress(Progress(step: .downloading, completedBytes: current, totalBytes: total))
        }
        report(0)

        try await withThrowingTaskGroup(of: Void.self) { group in
            var waiting = missing.makeIterator()
            for _ in 0..<4 {
                guard let layer = waiting.next() else { break }
                group.addTask { try await self.fetch(layer, report: report) }
            }
            while try await group.next() != nil {
                guard let layer = waiting.next() else { continue }
                group.addTask { try await self.fetch(layer, report: report) }
            }
        }
        return layers.map(\.descriptor.digest)
    }

    private static func layers(of image: Manifest.Image) async throws -> [Layer] {
        let reference = try Reference.parse(image.reference)
        let client = try RegistryClient(reference: image.reference)
        let root = try await client.resolve(name: reference.path, tag: reference.digest ?? "")
        var descriptor = root
        if root.mediaType == MediaTypes.index || root.mediaType == MediaTypes.dockerManifestList {
            let index: Index = try await client.fetch(name: reference.path, descriptor: root)
            guard let match = index.manifests.first(where: { $0.platform == .current }) else {
                throw UserFacingError("\(image.source) does not run on Apple silicon.")
            }
            descriptor = match
        }
        let manifest: ContainerizationOCI.Manifest = try await client.fetch(name: reference.path, descriptor: descriptor)
        return manifest.layers.map { Layer(image: image, repository: reference.path, descriptor: $0, client: client) }
    }

    /// Downloads one layer into the store, with a few attempts.
    private nonisolated func fetch(_ layer: Layer, report: @escaping @Sendable (Int64) -> Void) async throws {
        let attempts = 4
        try await Self.explainingFailure(of: layer.image) {
            for attempt in 1...attempts {
                let received = Mutex<Int64>(0)
                do {
                    try await self.content.ingest { directory in
                        let digest = try ParsedDigest(parsing: layer.descriptor.digest)
                        let file = directory.appending(path: digest.encoded)
                        // The client verifies the digest.
                        _ = try await layer.client.fetchBlob(name: layer.repository, descriptor: layer.descriptor, into: file) { events in
                            for case .addSize(let bytes) in events {
                                received.withLock { $0 += bytes }
                                report(bytes)
                            }
                        }
                    }
                    return
                } catch {
                    report(-received.withLock { $0 })
                    guard attempt < attempts, !Task.isCancelled else { throw error }
                    try await Task.sleep(for: .seconds(1 << attempt))
                }
            }
        }
    }

    private static func explainingFailure<T>(of image: Manifest.Image, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as UserFacingError {
            throw error
        } catch {
            if case RegistryClient.Error.invalidStatus(_, let status, _) = error {
                switch status.code {
                case 429:
                    throw UserFacingError("The download server is busy.", detail: "It limits how much can be downloaded from one address. Try again in a few hours. (\(image.source))")
                case 404:
                    throw UserFacingError("Part of the app is no longer available for download.", detail: "\(image.source) was removed by its publisher. The app has to be built again.")
                default: break
                }
            }
            throw UserFacingError(
                "\(image.source) could not be downloaded.",
                detail: "Check the internet connection and try again. What was already downloaded is kept.\n\n\(error)"
            )
        }
    }

    /// Unpacked images take about three times their download size, and the
    /// download itself is on disk at the same time.
    private func checkSpace(forDownload bytes: Int64) throws {
        let needed = bytes * 4
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let available = values.volumeAvailableCapacityForImportantUsage, available < needed else { return }
        throw UserFacingError(
            "There is not enough free space on this Mac.",
            detail: "Setting up the app needs \(needed.formatted(.byteCount(style: .file))), and \(available.formatted(.byteCount(style: .file))) are free."
        )
    }
}

import Foundation

/// An encrypted disk image of Apple's, attached to the Mac while it is in use.
///
/// macOS decrypts it, and shows it as a device that is never mounted. This app holds
/// that device exclusively, so that no other program can open it meanwhile.
///
/// A small guardian process attaches it, and detaches it when this app lets go or
/// ends, however that happens. `Record` is for when the guardian ends too.
final class AttachedDisk: Sendable {
    let device: FileHandle
    private let guardian: Guardian

    private init(device: FileHandle, guardian: Guardian) {
        self.device = device
        self.guardian = guardian
    }

    /// Makes an encrypted copy of a disk image.
    static func create(at url: URL, from source: URL, key: String) throws {
        let input = Pipe(), output = Pipe(), process = Process()
        process.executableURL = URL(filePath: "/usr/sbin/diskutil")
        process.arguments = ["image", "--stdinpassphrase", "create", "from", "--encrypt", "--format", "ASIF"] + [source, url].map { $0.path(percentEncoded: false) }
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, output)
        try process.run()
        try send(key, to: input)
        try input.fileHandleForWriting.close()
        let text = String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UserFacingError("The encrypted disk could not be made.", detail: text) }
    }

    /// `record` is a new file in a folder that `cleanUp` looks at later.
    static func attach(_ image: URL, key: String, record: URL) async throws -> AttachedDisk {
        // macOS would also attach an image that is not encrypted, and ask for nothing.
        let file = try FileHandle(forReadingFrom: image)
        guard try file.read(upToCount: 8) == Data("encrcdsa".utf8) else {
            throw UserFacingError("The data in this library is damaged.", detail: "Restore the library from a backup.")
        }
        let guardian = try await Guardian(attaching: image, key: key, record: record)
        // macOS looks at new disks for a moment. After a crash, the virtual machine
        // from before can still hold it, too.
        let deadline = ContinuousClock.now + .seconds(20)
        while true {
            let descriptor = open("/dev/r\(guardian.disk)", O_RDWR | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
            if descriptor >= 0 { return AttachedDisk(device: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), guardian: guardian) }
            let error = POSIXError.current
            guard ContinuousClock.now < deadline else {
                _ = await guardian.finish()
                throw UserFacingError("The library's disk is in use.", cause: error)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Call it when the virtual machine is gone. Everything is in the image after that.
    func detach() async -> Bool {
        try? device.close()
        return await guardian.finish()
    }

    /// Detaches a disk that a crash left behind, if it is still the one in the record.
    /// False if someone keeps using it.
    static func cleanUp(_ record: URL) async -> Bool {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", Guardian.script, "appifier-disk", "clean", record.path(percentEncoded: false)]
        return await withCheckedContinuation { done in
            process.terminationHandler = { done.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() } catch { done.resume(returning: false) }
        }
    }

    fileprivate static func send(_ key: String, to pipe: Pipe) throws {
        // Otherwise a process that ended early would end this app too.
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try pipe.fileHandleForWriting.write(contentsOf: Data(key.utf8))
    }
}

private final class Guardian: Sendable {
    let disk: String
    private nonisolated(unsafe) let process = Process()
    /// The guardian waits for its end. The system closes it when this app is gone.
    private let input = Pipe()

    /// The key only goes through pipes: printf is part of the shell, not a process.
    /// A device can get the name of an earlier one, so it is only ejected if it is
    /// still the same. That fails for as long as someone uses it. The third argument is
    /// how often to try; the guardian never gives up.
    static let script = """
        trap '' HUP INT QUIT TERM
        identity() { /usr/bin/stat -f %i.%c "/dev/$1" 2>/dev/null; }
        eject() {
            tries=$3
            while [ "$(identity "$1")" = "$2" ]; do
                [ "$tries" = 0 ] && return 1
                /usr/sbin/diskutil eject "$1" >/dev/null 2>&1 || /bin/sleep 0.2
                tries=$((tries - 1))
            done
        }
        if [ "$1" = clean ]; then
            read -r disk id <"$2" || exit 0
            eject "$disk" "$id" 40
            exit
        fi
        IFS= read -r key
        output=$(printf %s "$key" | /usr/sbin/diskutil image --stdinpassphrase attach --noMount "$3" 2>&1) || { echo "$output"; exit 1; }
        unset key
        disk=$(echo "$output" | /usr/bin/grep -oE 'disk[0-9]+' | /usr/bin/head -1)
        id=$(identity "$disk")
        echo "$disk $id" >"$2"
        echo "/dev/$disk"
        exec >/dev/null 2>&1
        while read -r _; do :; done
        eject "$disk" "$id" -1
        /bin/rm -f "$2"
        """

    init(attaching image: URL, key: String, record: URL) async throws {
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", Self.script, "appifier-disk", "attach", record.path(percentEncoded: false), image.path(percentEncoded: false)]
        (process.standardInput, process.standardOutput, process.standardError) = (input, output, output)
        try process.run()
        try AttachedDisk.send(key + "\n", to: input)
        let answer = try await Task.detached { String(decoding: try output.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self) }.value
        guard answer.hasPrefix("/dev/disk") else {
            throw UserFacingError("The data in this library is damaged.", detail: "Restore the library from a backup.\n\n\(answer)")
        }
        disk = answer.dropFirst("/dev/".count).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// False if the disk is still in use. The guardian keeps trying then.
    func finish() async -> Bool {
        try? input.fileHandleForWriting.close()
        let deadline = ContinuousClock.now + .seconds(30)
        while process.isRunning {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}

/// The disks that an encrypted document needs while it is open.
struct EncryptedDisks: Sendable {
    let library: AttachedDisk
    /// For what containers change outside the document. Nobody ever sees its key.
    let scratch: AttachedDisk

    init(_ package: LibraryPackage, key: LibraryKey, resources: AppResources, folder: URL) async throws {
        let image = folder.appending(path: "scratch.asif"), scratchKey = LibraryPackage.randomSecret()
        try AttachedDisk.create(at: image, from: resources.blankDisk, key: scratchKey)
        async let library = AttachedDisk.attach(package.disk(), key: key.diskKey, record: folder.appending(path: "library.\(Self.recordExtension)"))
        async let scratch = AttachedDisk.attach(image, key: scratchKey, record: folder.appending(path: "scratch.\(Self.recordExtension)"))
        (self.library, self.scratch) = try await (library, scratch)
    }

    func detach() async -> Bool {
        async let library = library.detach(), scratch = scratch.detach()
        return await (library, scratch) == (true, true)
    }

    private static let recordExtension = "attached"

    /// False if a disk is still attached.
    static func cleanUp(_ folder: URL) async -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == recordExtension { guard await AttachedDisk.cleanUp(file) else { return false } }
        return true
    }
}

// Writes the disk images that new documents start from, in Apple's sparse format
// (ASIF): one with an empty, journaled ext4 file system, and one with nothing at
// all. Encrypted documents need the second, because each has its own key.
//
// The builder runs this once per app. The app then only has to copy a small
// file, instead of attaching disks on the Mac of the person using it.
import ContainerizationEXT4
import Foundation
import SystemPackage

struct Failure: Error, CustomStringConvertible {
    let description: String
}

func run(_ program: String, _ arguments: [String]) throws -> String {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(filePath: program)
    process.arguments = arguments
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw Failure(description: "\(program) \(arguments.joined(separator: " ")): \(text)")
    }
    return text
}

/// Copies only the parts of a sparse file that hold data. Copying everything
/// would allocate the whole disk in the destination.
func copyData(from source: FileDescriptor, to destination: FileDescriptor) throws {
    let blockSize: Int64 = 4096
    let end = try source.seek(offset: 0, from: .end)
    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: Int(blockSize))
    defer { buffer.deallocate() }

    var position: Int64 = 0
    while position < end {
        let dataStart = lseek(source.rawValue, position, SEEK_DATA)
        guard dataStart >= 0 else { break }  // Only a hole is left.
        let dataEnd = lseek(source.rawValue, dataStart, SEEK_HOLE)
        // Devices only accept whole blocks.
        var offset = dataStart / blockSize * blockSize
        while offset < dataEnd {
            let wanted = min(Int64(buffer.count), end - offset)
            let count = try source.read(fromAbsoluteOffset: offset, into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<Int(wanted)]))
            try destination.writeAll(toAbsoluteOffset: offset, UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            offset += Int64(count)
        }
        position = max(offset, dataEnd)
    }
}

func makeDisks(blank output: String, empty: String, gibibytes: UInt64) throws {
    let raw = output + ".raw"
    defer { try? FileManager.default.removeItem(atPath: raw) }
    // The framework formats without a journal unless asked. Crash safety needs one.
    try EXT4.Formatter(FilePath(raw), minDiskSize: gibibytes << 30, journal: .init(defaultMode: .ordered)).close()
    let source = try FileDescriptor.open(raw, .readOnly)
    defer { try? source.close() }
    // The formatter can round up.
    let size = try source.seek(offset: 0, from: .end)

    try? FileManager.default.removeItem(atPath: output)
    _ = try run("/usr/sbin/diskutil", ["image", "create", "blank", "--format", "ASIF", "--fs", "none", "--size", "\(size)", output])
    try? FileManager.default.removeItem(atPath: empty)
    try FileManager.default.copyItem(atPath: output, toPath: empty)
    let attached = try run("/usr/sbin/diskutil", ["image", "attach", "--noMount", output])
    guard let device = attached.firstMatch(of: /\/dev\/(disk\d+)/)?.1 else {
        throw Failure(description: "cannot tell where the disk image was attached: \(attached)")
    }
    do {
        let destination = try FileDescriptor.open("/dev/r\(device)", .readWrite)
        defer { try? destination.close() }
        try copyData(from: source, to: destination)
    } catch {
        _ = try? run("/usr/bin/hdiutil", ["detach", "/dev/\(device)"])
        throw error
    }
    _ = try run("/usr/bin/hdiutil", ["detach", "/dev/\(device)"])
}

let arguments = CommandLine.arguments
guard arguments.count == 4, let size = UInt64(arguments[3]), size > 0 else {
    print("usage: AppifierMakeDisk <blank.asif> <empty.asif> <size in GiB>")
    exit(2)
}
do {
    try makeDisks(blank: arguments[1], empty: arguments[2], gibibytes: size)
} catch {
    FileHandle.standardError.write(Data("\(error)\n".utf8))
    exit(1)
}

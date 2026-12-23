import Containerization
import Foundation
import Synchronization

/// Splits what a process prints into lines.
final class LineWriter: Writer {
    private let pending = Mutex(Data())
    private let handle: @Sendable (String) -> Void

    init(_ handle: @escaping @Sendable (String) -> Void) {
        self.handle = handle
    }

    func write(_ data: Data) {
        let lines = pending.withLock { pending -> [String] in
            pending.append(data)
            var lines: [String] = []
            while let end = pending.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                pending = Data(pending[(end + 1)...])
            }
            return lines
        }
        lines.forEach(handle)
    }

    func close() {
        let rest = pending.withLock { pending in
            defer { pending = Data() }
            return pending
        }
        if !rest.isEmpty { handle(String(decoding: rest, as: UTF8.self)) }
    }
}

/// What one service prints.
final class ServiceLog: Sendable {
    private let recent = Mutex<[String]>([])
    private let write: @Sendable (String) -> Void

    /// `write` keeps a line for later.
    init(write: @escaping @Sendable (String) -> Void) {
        self.write = write
    }

    /// The last lines, to explain a failure.
    var recentLines: [String] { recent.withLock { $0 } }

    func append(_ line: String) {
        recent.withLock { recent in
            recent.append(line)
            if recent.count > 200 { recent.removeFirst() }
        }
        write(line)
    }
}

/// A log file on the Mac. The previous one is kept next to it.
final class LogFile: Sendable {
    private static let maximumSize = 20_000_000
    private struct State {
        var file: FileHandle?
        var size = 0
    }

    private let url: URL
    private let state = Mutex(State())

    init(url: URL) {
        self.url = url
        state.withLock { Self.startNewFile(&$0, at: url) }
    }

    func append(_ line: String) {
        state.withLock { state in
            let data = Data("\(line)\n".utf8)
            if state.size + data.count > Self.maximumSize { Self.startNewFile(&state, at: url) }
            try? state.file?.write(contentsOf: data)
            state.size += data.count
        }
    }

    private static func startNewFile(_ state: inout State, at url: URL) {
        let files = FileManager.default
        let previous = url.deletingPathExtension().appendingPathExtension("previous.log")
        try? files.removeItem(at: previous)
        try? files.moveItem(at: url, to: previous)
        files.createFile(atPath: url.path(percentEncoded: false), contents: nil, attributes: [.posixPermissions: 0o600])
        state.file = try? FileHandle(forWritingTo: url)
        state.size = 0
    }
}

/// Sends the logs of an encrypted document back into the virtual machine, which
/// keeps them on the document's own disk. On the Mac, anyone could read them.
/// cmd/appifier-guest/logs.go is the other half.
final class LibraryLogs: ReaderStream {
    private let lines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation

    init() {
        // Rather lose lines than fill the memory when the machine cannot keep up.
        (lines, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(50_000))
    }

    func stream() -> AsyncStream<Data> { lines }
    func append(_ line: String, of service: String) { continuation.yield(Data("\(service)\t\(line)\n".utf8)) }
    func finish() { continuation.finish() }
}

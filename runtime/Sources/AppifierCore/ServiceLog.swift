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

/// The log file of one service. The previous one is kept next to it.
final class ServiceLog: Sendable {
    private static let maximumSize = 20_000_000
    private struct State {
        var file: FileHandle?
        var size = 0
        var recent: [String] = []
    }

    private let url: URL
    private let state = Mutex(State())

    init(url: URL) {
        self.url = url
        state.withLock { Self.startNewFile(&$0, at: url) }
    }

    /// The last lines, to explain a failure.
    var recentLines: [String] { state.withLock { $0.recent } }

    func append(_ line: String) {
        state.withLock { state in
            state.recent.append(line)
            if state.recent.count > 30 { state.recent.removeFirst() }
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

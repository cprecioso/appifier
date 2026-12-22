import Foundation

/// Finds out whether the web page answers yet.
enum FrontendProbe {
    /// Waits until the page answers with anything but a server error.
    static func waitUntilReady(host: String, dial: FrontendDialer) async throws {
        while true {
            if let status = await status(host: host, dial: dial), status < 500 { return }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    private static func status(host: String, dial: FrontendDialer) async -> Int? {
        guard let connection = try? await dial() else { return nil }
        defer { try? connection.close() }
        let descriptor = connection.fileDescriptor
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(returning: request(on: descriptor, host: host))
            }
        }
    }

    /// Sends one request and reads the status line. Blocks for up to 10 seconds.
    private static func request(on descriptor: Int32, host: String) -> Int? {
        let text = "GET / HTTP/1.1\r\nHost: \(host)\r\nConnection: close\r\n\r\n"
        guard write(descriptor, text, text.utf8.count) == text.utf8.count else { return nil }
        // "HTTP/1.1 200"
        var answer: [UInt8] = []
        while answer.count < 12 {
            var event = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&event, 1, 10_000) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 12 - answer.count)
            let count = read(descriptor, &chunk, chunk.count)
            guard count > 0 else { return nil }
            answer += chunk[..<count]
        }
        let line = String(decoding: answer, as: UTF8.self)
        return line.hasPrefix("HTTP/") ? Int(line.suffix(3)) : nil
    }
}

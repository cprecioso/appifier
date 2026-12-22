import Foundation
import Testing

@testable import AppifierCore

/// Speaks SOCKS5 to a real proxy whose "page" answers with fixed bytes.
@Suite struct LoopbackProxyTests {
    private static let host = "test.localhost"

    /// Starts a proxy, connects, sends `bytes` and returns everything it answers.
    private func answer(to bytes: (_ password: String) -> [UInt8]) async throws -> [UInt8] {
        let proxy = try await LoopbackProxy.start(host: Self.host) {
            var ends: [Int32] = [0, 0]
            guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw POSIXError.current }
            let page = FileHandle(fileDescriptor: ends[0], closeOnDealloc: true)
            Task.detached {
                // Like a server that answers once it has the whole request.
                _ = try? page.readToEnd()
                try? page.write(contentsOf: Data("page".utf8))
                try? page.close()
            }
            return FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        }
        let password = proxy.password
        let connection = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(connection) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(proxy.port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(connection, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(connected == 0)
        let request = bytes(password)
        #expect(send(connection, request, request.count, 0) == request.count)
        shutdown(connection, SHUT_WR)
        let result = await Task.detached {
            var received: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 1024)
            while case let count = recv(connection, &buffer, buffer.count, 0), count > 0 { received += buffer[..<count] }
            return received
        }.value
        await proxy.stop()
        return result
    }

    private func login(_ password: String) -> [UInt8] {
        [5, 1, 2, 1, 8] + Array("appifier".utf8) + [UInt8(password.utf8.count)] + Array(password.utf8)
    }

    private func request(_ host: String, port: UInt8 = 80) -> [UInt8] {
        [5, 1, 0, 3, UInt8(host.utf8.count)] + Array(host.utf8) + [0, port]
    }

    @Test func servesThePageWithThePassword() async throws {
        let answer = try await answer { login($0) + request(Self.host) }
        #expect(answer == [5, 2, 1, 0] + [5, 0, 0, 1, 0, 0, 0, 0, 0, 0] + Array("page".utf8))
    }

    @Test func refusesWithoutAPassword() async throws {
        #expect(try await answer { _ in [5, 1, 0] + request(Self.host) } == [5, 0xFF])
    }

    @Test(arguments: ["", "wrong", String(repeating: "0", count: 64)])
    func refusesAWrongPassword(_ password: String) async throws {
        #expect(try await answer { _ in login(password) + request(Self.host) } == [5, 2, 1, 1])
    }

    @Test(arguments: ["example.com", "localhost", "127.0.0.1"])
    func refusesOtherHosts(_ host: String) async throws {
        #expect(try await answer { login($0) + request(host) }.prefix(6) == [5, 2, 1, 0, 5, 2])
    }

    @Test func refusesOtherPorts() async throws {
        #expect(try await answer { login($0) + request(Self.host, port: 22) }.prefix(6) == [5, 2, 1, 0, 5, 2])
    }

    @Test func ignoresPlainHTTP() async throws {
        #expect(try await answer { _ in Array("GET / HTTP/1.1\r\n\r\n".utf8) } == [])
    }
}

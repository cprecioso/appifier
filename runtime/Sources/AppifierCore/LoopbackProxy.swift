import Foundation
import NIOCore
import NIOPosix
import Network
import WebKit

/// Gives the web view a way in through a SOCKS5 proxy on 127.0.0.1.
///
/// WebKit cannot use a unix socket, so one TCP listener is unavoidable. Other
/// programs on the Mac can connect to it, but get nothing without the random
/// password, which only ever exists in this process. With it, they would still
/// only reach this one page: every other destination is refused.
package final class LoopbackProxy: FrontendTransport {
    private typealias Connection = NIOAsyncChannel<ByteBuffer, ByteBuffer>

    private static let user = "appifier"
    private static let handshakeTimeout = TimeAmount.seconds(10)

    package let url: URL
    package let port: Int
    let password: String
    private let server: Task<Void, Never>

    private init(url: URL, port: Int, password: String, server: Task<Void, Never>) {
        self.url = url
        self.port = port
        self.password = password
        self.server = server
    }

    /// `host` has to end in .localhost: WebKit treats that as a secure context.
    package static func start(host: String, dial: @escaping FrontendDialer) async throws -> LoopbackProxy {
        let password = LibraryPackage.randomSecret()
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(.allowRemoteHalfClosure, value: true)
            .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
            .bind(host: "127.0.0.1", port: 0) { channel in
                channel.eventLoop.makeCompletedFuture { try wrap(channel) }
            }
        guard let port = listener.channel.localAddress?.port, let url = URL(string: "http://\(host)/") else {
            throw UserFacingError("The app could not open its page.")
        }

        let session = Session(host: host, password: password, dial: dial)
        let server = Task {
            // Ends when the task is cancelled, which also closes every connection.
            _ = try? await listener.executeThenClose { connections in
                try await withThrowingDiscardingTaskGroup { group in
                    for try await connection in connections {
                        group.addTask { try? await session.serve(connection) }
                    }
                }
            }
        }
        return LoopbackProxy(url: url, port: port, password: password, server: server)
    }

    @MainActor package func configure(_ store: WKWebsiteDataStore) {
        guard let port = NWEndpoint.Port(rawValue: UInt16(port)) else { return }
        var proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: port))
        proxy.applyCredential(username: Self.user, password: password)
        proxy.allowFailover = false
        store.proxyConfigurations = [proxy]
    }

    package func stop() async {
        server.cancel()
        await server.value
    }

    private static func wrap(_ channel: any Channel) throws -> Connection {
        try Connection(wrappingChannelSynchronously: channel, configuration: .init(isOutboundHalfClosureEnabled: true))
    }

    // MARK: One connection

    private struct Session: Sendable {
        let host: String
        let password: String
        let dial: FrontendDialer

        func serve(_ client: Connection) async throws {
            try await client.executeThenClose { inbound, outbound in
                var reader = ByteReader(inbound)
                let timeout = client.channel.eventLoop.scheduleTask(in: handshakeTimeout) { client.channel.close(promise: nil) }
                defer { timeout.cancel() }

                guard try await authenticate(&reader, outbound), try await acceptsDestination(&reader, outbound) else { return }
                guard let page = try? await connect() else {
                    return try await outbound.write(Reply.connectionRefused.buffer)
                }
                timeout.cancel()
                try await page.executeThenClose { pageInbound, pageOutbound in
                    try await outbound.write(Reply.succeeded.buffer)
                    try await withThrowingTaskGroup(of: Void.self) { group in
                        group.addTask {
                            // Also after an error, or the web view would wait forever.
                            defer { outbound.finish() }
                            for try await data in pageInbound { try await outbound.write(data) }
                        }
                        while let data = try await reader.next() { try await pageOutbound.write(data) }
                        pageOutbound.finish()
                        try await group.waitForAll()
                    }
                }
            }
        }

        private func connect() async throws -> Connection {
            let handle = try await dial()
            defer { try? handle.close() }
            // The channel owns and closes its descriptor.
            let descriptor = dup(handle.fileDescriptor)
            guard descriptor >= 0 else { throw POSIXError.current }
            return try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                .channelOption(.allowRemoteHalfClosure, value: true)
                .withConnectedSocket(descriptor) { channel in
                    channel.eventLoop.makeCompletedFuture { try wrap(channel) }
                }
        }

        /// RFC 1928 greeting, then RFC 1929 user name and password.
        private func authenticate(_ reader: inout ByteReader, _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws -> Bool {
            let greeting = try await reader.read(2)
            guard greeting[0] == 5 else { return false }
            let methods = try await reader.read(Int(greeting[1]))
            guard methods.contains(2) else {
                try await outbound.write(ByteBuffer(bytes: [5, 0xFF]))
                return false
            }
            try await outbound.write(ByteBuffer(bytes: [5, 2]))

            let version = try await reader.read(1)
            let user = try await reader.read(Int(reader.read(1)[0]))
            let attempt = try await reader.read(Int(reader.read(1)[0]))
            let accepted = version[0] == 1 && user == Array(LoopbackProxy.user.utf8) && Self.equal(attempt, Array(password.utf8))
            try await outbound.write(ByteBuffer(bytes: [1, accepted ? 0 : 1]))
            return accepted
        }

        private func acceptsDestination(_ reader: inout ByteReader, _ outbound: NIOAsyncChannelOutboundWriter<ByteBuffer>) async throws -> Bool {
            let request = try await reader.read(4)
            let isConnect = request[0] == 5 && request[1] == 1
            let isHostName = request[3] == 3
            guard isConnect, isHostName else {
                try await outbound.write(Reply.notAllowed.buffer)
                return false
            }
            let name = try await reader.read(Int(reader.read(1)[0]))
            let port = try await reader.read(2)
            guard name == Array(host.utf8), port == [0, 80] else {
                try await outbound.write(Reply.notAllowed.buffer)
                return false
            }
            return true
        }

        /// Takes the same time wherever the first difference is.
        private static func equal(_ a: [UInt8], _ b: [UInt8]) -> Bool {
            a.count == b.count && zip(a, b).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
        }
    }

    private enum Reply: UInt8 {
        case succeeded = 0
        case notAllowed = 2
        case connectionRefused = 5

        var buffer: ByteBuffer { ByteBuffer(bytes: [5, rawValue, 0, 1, 0, 0, 0, 0, 0, 0]) }
    }
}

/// Reads exact amounts from a connection, then whatever comes.
private struct ByteReader {
    private var iterator: NIOAsyncChannelInboundStream<ByteBuffer>.AsyncIterator
    private var buffer = ByteBuffer()

    init(_ stream: NIOAsyncChannelInboundStream<ByteBuffer>) {
        iterator = stream.makeAsyncIterator()
    }

    mutating func read(_ count: Int) async throws -> [UInt8] {
        while true {
            if let bytes = buffer.readBytes(length: count) { return bytes }
            guard var more = try await iterator.next() else { throw ChannelError.inputClosed }
            buffer.writeBuffer(&more)
        }
    }

    mutating func next() async throws -> ByteBuffer? {
        if buffer.readableBytes > 0 {
            defer { buffer.clear() }
            return buffer
        }
        return try await iterator.next()
    }
}

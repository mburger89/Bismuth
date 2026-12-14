import Darwin
import Dispatch
import Foundation

public final class SocketClient: @unchecked Sendable {
    public enum ConnectError: Error, Equatable {
        case pathTooLong
        case failed(Int32)
    }

    public struct Closed: Error, Equatable {}

    public let lines: AsyncThrowingStream<Data, Error>
    private let connection: Connection

    private init(connection: Connection, lines: AsyncThrowingStream<Data, Error>) {
        self.connection = connection
        self.lines = lines
    }

    /// Connects to the server socket. An AF_UNIX connect completes at once, so a missing or refused socket fails
    /// immediately and the caller decides what to do (see `SocketServer.isServed`); `timeout` is kept for the
    /// caller's contract and is not needed to wait.
    public static func connect(path: URL, timeout: Duration) throws -> SocketClient {
        var address: sockaddr_un
        do { address = try SocketAddress.make(path.path) } catch { throw ConnectError.pathTooLong }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ConnectError.failed(errno) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let error = errno
        guard result == 0 else {
            Darwin.close(fd)
            throw ConnectError.failed(error)
        }
        guard SocketAddress.configure(fd) else {
            let failure = errno
            Darwin.close(fd)
            throw ConnectError.failed(failure)
        }
        return make(fd: fd)
    }

    private static func make(fd: Int32) -> SocketClient {
        let queue = DispatchQueue(label: "bismuth.socket-client")
        let connection = Connection(fd: fd, id: 0, queue: queue, maxBuffered: 64 << 20)
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        connection.onLine = { continuation.yield($0) }
        connection.onClose = { [weak connection] in continuation.finish(throwing: connection?.closeError) }
        continuation.onTermination = { [connection] _ in connection.close() }
        queue.async { connection.start() }
        return SocketClient(connection: connection, lines: stream)
    }

    deinit { connection.close() }

    public func send(_ line: Data) throws {
        guard connection.send(line) else { throw Closed() }
    }

    public func close() { connection.close() }
}

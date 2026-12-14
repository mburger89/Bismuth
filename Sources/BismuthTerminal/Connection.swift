import BismuthCore
import Foundation

/// The session's link to the app: whole requests out, decoded messages in.
public protocol RemoteConnection: AnyObject, Sendable {
    /// Ends when the connection closes; throws when it fails.
    var messages: AsyncThrowingStream<ServerMessage, Error> { get }
    func send(_ message: ClientMessage) throws
    func close()
}

/// A `RemoteConnection` over the app's Unix socket.
public final class SocketConnection: RemoteConnection {
    public let messages: AsyncThrowingStream<ServerMessage, Error>
    private let client: SocketClient

    public init(_ client: SocketClient) {
        self.client = client
        let decoder = RemoteProtocol.makeDecoder()
        let lines = client.lines
        messages = AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await line in lines {
                        // A line this client cannot read (a newer app's event) is skipped, not fatal.
                        if let message = try? decoder.decode(ServerMessage.self, from: line) { continuation.yield(message) }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// `SocketClient.send` adds the newline itself, so the encoded line goes without its own.
    public func send(_ message: ClientMessage) throws { try client.send(Data(try message.encodedLine().dropLast())) }
    public func close() { client.close() }
}

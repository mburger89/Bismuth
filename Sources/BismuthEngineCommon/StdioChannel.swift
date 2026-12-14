import BismuthCore
import Foundation

/// The helper's side of the pipes: the UI process writes requests to our stdin and reads replies from our stdout.
package final class StdioChannel: RPCByteChannel, @unchecked Sendable {
    package let incoming: AsyncStream<Data>
    private let output: FileHandle
    private let queue = DispatchQueue(label: "bismuth.engine.stdout")

    /// `onEOF` runs once when the input closes (the UI process is gone).
    package init(input: FileHandle = .standardInput, output: FileHandle = .standardOutput, onEOF: (@Sendable () -> Void)? = nil) {
        self.output = output
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        incoming = stream
        input.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                continuation.finish()
                onEOF?()
                return
            }
            continuation.yield(data)
        }
    }

    package func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try self.output.write(contentsOf: data)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    package func close() async {}
}

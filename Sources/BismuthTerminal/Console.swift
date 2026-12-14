import Darwin
import Foundation

/// Lines the user types. `lines` ends at end of input.
public protocol LineInput: Sendable {
    var lines: AsyncStream<String> { get }
    /// Stops reading stdin so a child (the editor) can have the terminal; `resume` takes it back.
    func pause()
    func resume()
}

public protocol TextOutput: Sendable {
    func write(_ text: String)
    func writeError(_ text: String)
}

public struct StandardOutput: TextOutput {
    public init() {}

    public func write(_ text: String) { Self.put(text, to: STDOUT_FILENO) }
    public func writeError(_ text: String) { Self.put(text, to: STDERR_FILENO) }

    private static func put(_ text: String, to descriptor: Int32) {
        var bytes = Array(text.utf8)[...]
        while !bytes.isEmpty {
            let written = bytes.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            if written < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }
            bytes = bytes.dropFirst(written)
        }
    }
}

/// Reads stdin on a background thread, a line at a time, in the terminal's own line mode (so the tty does the
/// editing and the echo, which is robust over ssh and mosh). It polls with a short timeout and holds a lock while it
/// reads, so `pause` returns only when the thread is not touching stdin.
public final class StandardInput: LineInput, @unchecked Sendable {
    public let lines: AsyncStream<String>
    private let lock = NSLock()
    private var paused = false

    public init(descriptor: Int32 = STDIN_FILENO) {
        let (stream, continuation) = AsyncStream<String>.makeStream()
        lines = stream
        let thread = Thread { [self] in self.readLoop(descriptor, continuation) }
        thread.name = "bismuth.stdin"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    public func pause() {
        lock.lock()
        paused = true
        lock.unlock()
    }

    public func resume() {
        lock.lock()
        paused = false
        lock.unlock()
    }

    private func readLoop(_ descriptor: Int32, _ continuation: AsyncStream<String>.Continuation) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            lock.lock()
            let isPaused = paused
            var ended = false
            if !isPaused {
                var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                if poll(&poller, 1, 100) > 0 {
                    let count = read(descriptor, &buffer, buffer.count)
                    if count > 0 {
                        pending.append(contentsOf: buffer[0..<count])
                    } else if count == 0 || (errno != EINTR && errno != EAGAIN) {
                        ended = true
                    }
                }
            }
            lock.unlock()
            if isPaused { usleep(50_000); continue }
            while let newline = pending.firstIndex(of: 0x0A) {
                let line = pending[pending.startIndex..<newline]
                continuation.yield(String(decoding: line, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                pending.removeSubrange(pending.startIndex...newline)
            }
            if ended {
                if !pending.isEmpty { continuation.yield(String(decoding: pending, as: UTF8.self)) }
                continuation.finish()
                return
            }
        }
    }
}

public enum Terminal {
    /// The terminal's width in columns: the tty, else `COLUMNS`, else 80.
    public static func width(environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        var size = winsize()
        if ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 { return Int(size.ws_col) }
        if let columns = environment["COLUMNS"].flatMap({ Int($0) }), columns > 0 { return columns }
        return 80
    }
}

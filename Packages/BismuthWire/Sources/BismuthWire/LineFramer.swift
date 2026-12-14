import Foundation

/// Splits a byte stream into newline-terminated lines. Work is linear in the bytes appended.
///
/// After `append` throws `Overflow` the framer's buffer is in an undefined state: discard the framer (and normally the
/// connection) rather than keep appending to it.
public struct LineFramer: Sendable {
    public struct Overflow: Error, Equatable {
        /// A line passed `maxLine` bytes.
        public init() {}
    }

    public let maxLine: Int
    /// Bytes received that do not yet end in a newline.
    private var pending = Data()

    public init(maxLine: Int = 32 * 1024 * 1024) { self.maxLine = maxLine }

    /// Returns every complete line (without the newline); a partial tail waits for more data.
    public mutating func append(_ data: Data) throws -> [Data] {
        // Only the new bytes can hold a newline: everything in `pending` was already scanned.
        let scanStart = pending.count
        pending.append(data)
        var lines: [Data] = []
        var lineStart = 0
        var overflow = false
        pending.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var index = scanStart
            let end = raw.count
            while index < end {
                guard let found = memchr(base + index, 0x0A, end - index) else { break }
                let newline = base.distance(to: UnsafeRawPointer(found))
                if newline - lineStart > maxLine { overflow = true; return }
                lines.append(Data(raw[lineStart..<newline]))
                lineStart = newline + 1
                index = lineStart
            }
            if end - lineStart > maxLine { overflow = true }
        }
        if overflow { throw Overflow() }
        if lineStart > 0 { pending.removeSubrange(0..<lineStart) }
        return lines
    }
}

import Foundation

/// Turns a stream of token byte pieces into text. A token can end in the middle of a multi-byte character; the bytes
/// of that character are held back until the rest arrives. Bytes that can never become valid UTF-8 are dropped, so the
/// output never contains U+FFFD.
package struct UTF8Assembler {
    private var pending: [UInt8] = []

    package init() {}

    /// The text that is complete after adding `bytes`; an unfinished trailing character stays buffered.
    package mutating func append(_ bytes: some Sequence<UInt8>) -> String {
        // Fast path: nothing held back and plain ASCII, the usual token.
        if pending.isEmpty, let text = bytes.withContiguousStorageIfAvailable({ buffer -> String? in
            buffer.allSatisfy { $0 < 0x80 } ? String(decoding: buffer, as: UTF8.self) : nil
        }), let text { return text }
        pending.append(contentsOf: bytes)
        var valid: [UInt8] = []
        valid.reserveCapacity(pending.count)
        var index = 0
        scan: while index < pending.count {
            let lead = pending[index]
            let needed: Int
            switch lead {
            case 0x00...0x7F:
                valid.append(lead)
                index += 1
                continue scan
            case 0xC2...0xDF: needed = 2
            case 0xE0...0xEF: needed = 3
            case 0xF0...0xF4: needed = 4
            default:
                index += 1  // stray continuation byte or an impossible lead
                continue scan
            }
            let available = min(needed, pending.count - index)
            // A non-continuation byte inside the sequence means the lead can never complete.
            for offset in 1..<max(available, 1) where pending[index + offset] & 0xC0 != 0x80 {
                index += 1
                continue scan
            }
            if available < needed { break scan }  // incomplete so far: wait for more bytes
            let slice = pending[index..<(index + needed)]
            if String(bytes: slice, encoding: .utf8) != nil { valid.append(contentsOf: slice) }
            index += needed
        }
        pending = index >= pending.count ? [] : Array(pending[index...])
        return valid.isEmpty ? "" : String(decoding: valid, as: UTF8.self)
    }

    /// Ends the stream. A character that never completed is dropped.
    package mutating func finish() -> String {
        pending.removeAll()
        return ""
    }
}

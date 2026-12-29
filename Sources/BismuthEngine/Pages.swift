import Foundation

/// The large buffers of saved chats, straight from the system and given back to it when the last `Data` over them goes.
/// malloc keeps the large blocks it gets back, still counted against the process, and a chat's next copy, a little larger,
/// fits none of them. Such a `Data` is only sliced: appending to it, joining it or writing into it copies it into
/// malloc's memory after all.
enum Pages {
    /// The system had no memory, or what was to fill it did not: no save, or a normal read.
    struct Failed: Error {}

    /// `count` bytes, all written by `fill`.
    static func data(_ count: Int, fill: (UnsafeMutableRawBufferPointer) throws -> Void) throws -> Data {
        guard count > 0 else { return Data() }
        guard let start = mmap(nil, count, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), start != MAP_FAILED else {
            throw Failed()
        }
        do {
            try fill(UnsafeMutableRawBufferPointer(start: start, count: count))
        } catch {
            munmap(start, count)
            throw error
        }
        return Data(bytesNoCopy: start, count: count, deallocator: .custom { munmap($0, $1) })
    }

    static func joined(_ parts: [Data]) throws -> Data {
        try data(parts.reduce(0) { $0 + $1.count }) { out in
            var at = 0
            for part in parts {
                UnsafeMutableRawBufferPointer(rebasing: out[at...]).copyBytes(from: part)
                at += part.count
            }
        }
    }
}

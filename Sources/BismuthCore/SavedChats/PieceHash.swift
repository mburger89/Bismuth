import CryptoKit
import Foundation

/// One item of a prompt, as far as saving is concerned: a token, or a picture or video moment taking several positions.
public enum SavedItem: Sendable, Equatable {
    case token(Int32)
    case picture(id: String, positions: Int)

    var width: Int {
        switch self {
        case .token: 1
        case .picture(_, let positions): positions
        }
    }

    fileprivate func encode(into data: inout Data) {
        func add<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        switch self {
        case .token(let token):
            data.append(0)
            add(token)
        case .picture(let id, let positions):
            data.append(1)
            add(Int64(id.utf8.count))
            data.append(contentsOf: id.utf8)
            add(Int64(positions))
        }
    }
}

/// Hashes of the whole pieces of `items`, each over the key, the hash before it and its own items. A picture is never split: the
/// piece ends before or after it, whichever is nearer to 512, so pieces can be shorter or longer than 512 positions.
public enum PieceHash {
    public static let pieceSize = 512

    public static func pieces(_ items: [SavedItem], key: SaveKey) -> [(hash: String, positions: Range<Int>)] {
        var out: [(hash: String, positions: Range<Int>)] = []
        var previous = ""
        var data = Data()
        var start = 0, size = 0
        func close() {
            var hasher = SHA256()
            // Both are hex of one length, or empty for the first piece.
            hasher.update(data: Data("\(key.name)/\(previous)/".utf8))
            hasher.update(data: data)
            previous = hasher.finalize().hex
            out.append((previous, start..<(start + size)))
            start += size
            size = 0
            data.removeAll(keepingCapacity: true)
        }
        for item in items {
            let after = size + item.width
            if size > 0, after > pieceSize, after - pieceSize > pieceSize - size { close() }
            item.encode(into: &data)
            size += item.width
            if size >= pieceSize { close() }
        }
        return out
    }

    /// The hash of the items covering the first `positions` positions (`SavedPoint.itemsHash`); nil when they don't end on an
    /// item's boundary.
    public static func prefix(_ items: [SavedItem], positions: Int) -> String? {
        var data = Data()
        var size = 0
        for item in items where size < positions {
            item.encode(into: &data)
            size += item.width
        }
        return size == positions ? SHA256.hash(data: data).hex : nil
    }
}

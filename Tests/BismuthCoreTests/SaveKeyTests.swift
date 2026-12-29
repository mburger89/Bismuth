import Foundation
import Testing
@testable import BismuthCore

@Suite struct SaveKeyTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-savekey-\(UUID().uuidString)")

    private func file(_ name: String, _ bytes: Int = 10, date: TimeInterval = 1_000_000) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(name)
        try Data(repeating: 1, count: bytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: date)], ofItemAtPath: url.path)
        return url
    }

    private func name(_ model: URL, kvCache: KVCacheType = .q8_0, build: String = "b1", drafter: URL? = nil,
                      projector: URL? = nil, contextLength: Int? = nil) throws -> String {
        try SaveKey.make(model: model, kvCache: kvCache, build: build, drafter: drafter, projector: projector,
                         contextLength: contextLength).name
    }

    @Test func everythingTheStateDependsOnChangesTheKey() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try file("model.gguf"), drafter = try file("drafter.gguf"), projector = try file("mmproj.gguf")
        let base = try name(model)
        #expect(try name(model) == base)
        #expect(try name(model, kvCache: .f16) != base)
        #expect(try name(model, build: "b2") != base)
        #expect(try name(model, drafter: drafter) != base)
        #expect(try name(model, projector: projector) != base)
        // The same file in another role is another key.
        #expect(try name(model, drafter: drafter) != name(model, projector: drafter))
        _ = try file("model.gguf", 11)
        let longer = try name(model)
        #expect(longer != base)
        _ = try file("model.gguf", 11, date: 2_000_000)
        #expect(try name(model) != longer)

        let withDrafter = try name(model, drafter: drafter), withProjector = try name(model, projector: projector)
        _ = try file("drafter.gguf", 12)
        _ = try file("mmproj.gguf", 10, date: 3_000_000)
        #expect(try name(model, drafter: drafter) != withDrafter)
        #expect(try name(model, projector: projector) != withProjector)
    }

    @Test func contextLengthOnlyCountsWhenGiven() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = try file("model.gguf")
        let base = try name(model)
        #expect(try name(model, contextLength: nil) == base)
        #expect(try name(model, contextLength: 8192) != base)
        #expect(try name(model, contextLength: 8192) != name(model, contextLength: 4096))
    }

    /// A model kept on another drive is reached through a link: the file behind it is what counts.
    @Test func aLinkedModelIsReadThroughTheLink() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let target = try file("target.gguf")
        let link = folder.appendingPathComponent("link.gguf")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let base = try name(link)
        _ = try file("target.gguf", 10, date: 2_000_000)
        #expect(try name(link) != base)
    }

    @Test func everyPartOfASplitModelCounts() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = try file("m-00001-of-00002.gguf")
        let alone = try name(first)
        _ = try file("m-00002-of-00002.gguf")
        let both = try name(first)
        #expect(both != alone)
        _ = try file("m-00002-of-00002.gguf", 10, date: 2_000_000)
        #expect(try name(first) != both)
    }

    @Test func aMissingFileThrows() {
        #expect(throws: (any Error).self) { try name(folder.appendingPathComponent("none.gguf")) }
    }

    @Test func picturesAreNeverSplitAndPiecesChain() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = try SaveKey.make(model: file("model.gguf"), kvCache: .q8_0, build: "b", drafter: nil, projector: nil, contextLength: nil)
        let tokens = (0..<1100).map { SavedItem.token(Int32($0)) }
        #expect(PieceHash.pieces(tokens, key: key).map(\.positions) == [0..<512, 512..<1024])
        // Mostly past the boundary: the piece ends before the picture. Mostly before it: after.
        let before = tokens.prefix(500) + [.picture(id: "a", positions: 100)] + tokens.prefix(512)
        #expect(PieceHash.pieces(Array(before), key: key).map(\.positions) == [0..<500, 500..<1012])
        let after = tokens.prefix(500) + [.picture(id: "a", positions: 20)] + tokens.prefix(512)
        #expect(PieceHash.pieces(Array(after), key: key).map(\.positions) == [0..<520, 520..<1032])
        // A shared beginning gives the same pieces; a change in one changes it and all after it.
        var other = tokens
        other[600] = .token(-1)
        let a = PieceHash.pieces(tokens, key: key).map(\.hash), b = PieceHash.pieces(other, key: key).map(\.hash)
        #expect(a[0] == b[0] && a[1] != b[1])
        other = tokens
        other[0] = .token(-1)
        let c = PieceHash.pieces(other, key: key).map(\.hash)
        #expect(a[0] != c[0] && a[1] != c[1])
        let d = PieceHash.pieces(Array(before), key: key)
        let e = PieceHash.pieces(Array(tokens.prefix(500) + [.picture(id: "b", positions: 100)] + tokens.prefix(512)), key: key)
        #expect(d[0].hash == e[0].hash && d[1].hash != e[1].hash)
    }

    @Test func aPrefixHashEndsOnAnItem() {
        let items: [SavedItem] = [.token(1), .picture(id: "a", positions: 10), .token(2)]
        #expect(PieceHash.prefix(items, positions: 11) == PieceHash.prefix(Array(items.prefix(2)), positions: 11))
        #expect(PieceHash.prefix(items, positions: 11) != nil)
        #expect(PieceHash.prefix(items, positions: 5) == nil)
        #expect(PieceHash.prefix(items, positions: 13) == nil)
        #expect(PieceHash.prefix(items, positions: 1) != PieceHash.prefix(items, positions: 11))
    }
}

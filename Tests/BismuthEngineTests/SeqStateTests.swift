import Foundation
import Testing
@testable import BismuthEngine

/// Blobs built by hand in llama.cpp b13468's layout: two layers, K rows of 3 bytes, V rows of 5.
struct SeqStateTests {
    private struct Blob {
        var positions: [Int32]
        var ext = false
        var fixed = Data()
        var valueLayers = 2
        var magic: UInt32 = 0xaf14_3cd8
        var streams: UInt32 = 1
        var cellCount: UInt32?
        var vTrans: UInt32 = 0
        var layers: UInt32 = 2
        var rowSize: UInt64?
        var sequence: Int32 = 0

        /// The bytes of cell `cell`'s row in tensor `tensor` (K of both layers, then V).
        static func row(tensor: Int, cell: Int, size: Int) -> [UInt8] {
            (0..<size).map { UInt8(truncatingIfNeeded: tensor * 64 + cell * 5 + $0) }
        }

        static func record(cell: Int, position: Int32, ext: Bool, sequence: Int32 = 0) -> Data {
            var data = Data()
            data.add(position)
            data.add(UInt32(1))
            if ext {
                data.add(Int32(cell + 100))
                data.add(Int32(cell + 200))
                data.add(Int32(cell + 300))
            }
            data.add(sequence)
            return data
        }

        var data: Data {
            var data = Data()
            data.add(magic)
            data.add(sequence)
            data.add(streams)
            data.add(cellCount ?? UInt32(positions.count))
            for (cell, position) in positions.enumerated() { data.append(Self.record(cell: cell, position: position, ext: ext, sequence: sequence)) }
            data.add(vTrans)
            data.add(layers)
            data.add(UInt32(0))
            data.add(UInt32(1))
            for tensor in 0..<(2 + valueLayers) {
                let size = tensor < 2 ? 3 : 5
                data.add(Int32(tensor < 2 ? 1 : 8))
                data.add(rowSize ?? UInt64(size))
                for cell in positions.indices { data.append(contentsOf: Self.row(tensor: tensor, cell: cell, size: size)) }
            }
            data.append(fixed)
            return data
        }
    }

    private static let shuffled: [Int32] = [6, 0, 1, 9, 10, 2, 3, 4, 8, 5, 7]
    private static let fixedPart = Data((0..<40).map { UInt8(truncatingIfNeeded: $0 * 7) })

    /// Each cell's position, record and rows, in position order.
    private static func cells(_ blob: Data, _ state: SeqState) -> [(position: Int32, bytes: [UInt8])] {
        let count = state.positions.count
        let record = state.layout.ext ? 24 : 12
        let bytes = [UInt8](blob)
        var offset = 16 + count * record + 16
        var cells = state.positions.indices.map { Array(bytes[(16 + $0 * record)..<(16 + ($0 + 1) * record)]) }
        for tensor in state.layout.keys + state.layout.values {
            offset += 12
            for cell in 0..<count {
                cells[cell] += bytes[offset..<(offset + tensor.rowSize)]
                offset += tensor.rowSize
            }
        }
        return zip(state.positions, cells).map { ($0, $1) }.sorted { $0.0 < $1.0 }
    }

    @Test(arguments: [false, true], [false, true])
    func cutsJoinToTheSameState(ext: Bool, fixed: Bool) throws {
        for valueLayers in [2, 1, 0] {
            var blob = Blob(positions: Self.shuffled, ext: ext, fixed: fixed ? Self.fixedPart : Data())
            blob.valueLayers = valueLayers
            let original = blob.data
            let state = try SeqState(original, fixedBytes: blob.fixed.count)
            #expect(state.positions == Self.shuffled)
            #expect(state.layout.ext == ext)
            #expect(state.layout.keys.map(\.rowSize) == [3, 3])
            #expect(state.layout.values.map(\.rowSize) == Array(repeating: 5, count: valueLayers))
            #expect(state.fixed == (original.count - blob.fixed.count)..<original.count)

            let cuts = [try state.cut(0..<4), try state.cut(4..<8), try state.cut(8..<11)]
            let joined = try SeqState.join(layout: state.layout, cuts: cuts, fixed: blob.fixed)
            let restored = try SeqState(joined, fixedBytes: blob.fixed.count)
            #expect(restored.positions == (0..<11).map { Int32($0) })
            #expect(restored.layout == state.layout)
            #expect(joined.suffix(blob.fixed.count) == blob.fixed)
            let before = Self.cells(original, state)
            let after = Self.cells(joined, restored)
            #expect(before.map(\.position) == after.map(\.position))
            #expect(before.map(\.bytes) == after.map(\.bytes))

            var ordered = blob
            ordered.positions = (0..<11).map { Int32($0) }
            let inOrder = try SeqState(ordered.data, fixedBytes: ordered.fixed.count)
            #expect(try SeqState.join(layout: inOrder.layout, cuts: [try inOrder.cut(0..<11)], fixed: ordered.fixed) == ordered.data)
        }
    }

    @Test(arguments: [false, true]) func anotherSequencesStateCutsToTheSameBytes(ext: Bool) throws {
        var blob = Blob(positions: Self.shuffled, ext: ext)
        let first = try SeqState(blob.data, fixedBytes: 0)
        blob.sequence = 1
        let second = try SeqState(blob.data, fixedBytes: 0)
        #expect(try first.cut(0..<4) == second.cut(0..<4))
        #expect(try second.cut(20..<30).isEmpty)
        _ = try SeqState.join(layout: second.layout, cuts: [try second.cut(0..<11)], fixed: Data())
    }

    @Test func aSliceOfABufferReadsTheSame() throws {
        let blob = Blob(positions: Self.shuffled, fixed: Self.fixedPart)
        let slice = (Data([1, 2, 3]) + blob.data).dropFirst(3)
        let state = try SeqState(slice, fixedBytes: 40)
        #expect(try SeqState.join(layout: state.layout, cuts: [try state.cut(0..<11)], fixed: Self.fixedPart)
            == SeqState.join(layout: state.layout,
                             cuts: [SeqState(blob.data, fixedBytes: 40).cut(0..<11)], fixed: Self.fixedPart))
    }

    @Test func cellsSharingAPositionStayTogether() throws {
        let positions: [Int32] = [0, 1, 2, 3, 4, 4, 4, 4, 4, 5, 6]
        let state = try SeqState(Blob(positions: positions, ext: true).data, fixedBytes: 0)
        let stride = 24 + 3 + 3 + 5 + 5
        #expect(try state.cut(0..<4).count == 4 * stride)
        #expect(try state.cut(4..<8).count == 7 * stride)
        #expect(try state.cut(8..<11).isEmpty)
        // The five keep their order.
        let cut = try [UInt8](state.cut(4..<8))
        for (index, cell) in (4..<9).enumerated() {
            #expect(Array(cut[(index * 24)..<((index + 1) * 24)]) == [UInt8](Blob.record(cell: cell, position: 4, ext: true)))
        }
    }

    @Test func theLayoutSurvivesCoding() throws {
        let state = try SeqState(Blob(positions: Self.shuffled, ext: true).data, fixedBytes: 0)
        let coded = try JSONEncoder().encode(state.layout)
        #expect(try JSONDecoder().decode(SeqState.Layout.self, from: coded) == state.layout)
    }

    @Test func anythingOddIsRefused() throws {
        func refused(_ name: String, fixedBytes: Int = 0, _ change: (inout Blob) -> Void) {
            var blob = Blob(positions: Self.shuffled)
            change(&blob)
            #expect(throws: SeqState.Problem.self, "\(name)") { try SeqState(blob.data, fixedBytes: fixedBytes) }
        }
        refused("magic") { $0.magic = 1 }
        refused("streams") { $0.streams = 2 }
        refused("v_trans") { $0.vTrans = 1 }
        refused("no cells") { $0.cellCount = 0 }
        refused("too many cells") { $0.cellCount = .max }
        refused("too many layers") { $0.layers = .max }
        refused("no layers") { $0.layers = 0 }
        refused("more V than K") { $0.valueLayers = 3 }
        refused("empty rows") { $0.rowSize = 0 }
        refused("row size past Int") { $0.rowSize = .max }
        // 11 rows of this many bytes overflow.
        refused("rows overflow") { $0.rowSize = UInt64(Int.max / 4) }
        refused("negative fixed", fixedBytes: -1) { _ in }
        refused("fixed past the blob", fixedBytes: .max) { _ in }

        let blob = Blob(positions: Self.shuffled, ext: true, fixed: Self.fixedPart).data
        #expect(throws: SeqState.Problem.self) { try SeqState(blob.dropLast(), fixedBytes: 40) }
        #expect(throws: SeqState.Problem.self) { try SeqState(blob + [0], fixedBytes: 40) }
        // A shorter blob reads only where what is gone looks like value tensors a model may not have.
        for length in 0..<blob.count {
            let values = (try? SeqState(blob.prefix(length), fixedBytes: 40))?.layout.values.count
            #expect(values ?? 0 < 2, "\(length) bytes")
        }
        // Damaged bytes either read as something or are refused; none of them trap.
        for index in blob.indices {
            var damaged = blob
            damaged[index] ^= 0xff
            if let state = try? SeqState(damaged, fixedBytes: 40) { _ = try state.cut(0..<11) }
        }
    }

    @Test func joinRefusesWhatDoesNotFit() throws {
        let state = try SeqState(Blob(positions: Self.shuffled).data, fixedBytes: 0)
        let cut = try state.cut(0..<11)
        func refused(_ name: String, _ layout: SeqState.Layout, _ cuts: [Data]) {
            #expect(throws: SeqState.Problem.self, "\(name)") { try SeqState.join(layout: layout, cuts: cuts, fixed: Data()) }
        }
        refused("no cuts", state.layout, [])
        refused("only empty cuts", state.layout, [Data()])
        refused("a byte missing", state.layout, [cut.dropLast()])
        var damaged = cut
        damaged[4] = 2  // the first record's sequence count
        refused("a record of two sequences", state.layout, [damaged])
        var layout = state.layout
        layout.keys[0].rowSize = .max
        refused("stride overflows", layout, [cut])
        layout.keys[0].rowSize = -12
        refused("negative row", layout, [cut])
        layout = state.layout
        layout.keys = []
        refused("no layers", layout, [cut])
    }
}

private extension Data {
    mutating func add<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}

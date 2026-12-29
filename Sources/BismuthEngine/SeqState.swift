import Foundation

/// llama.cpp b13468's `llama_state_seq_get_data` bytes, read strictly. Offsets only; nothing is copied while parsing.
///
/// Little-endian and unaligned: magic, sequence; streams (1), cells; per cell position, sequence count (1), an M-RoPE
/// model's 12 extra bytes, sequence; v_trans (0), layers, n_rot_k, n_rot_v; every layer's K tensor, then the V tensors there
/// are (type, row size, rows in cell order); then the recurrent part. Nothing says whether the extra bytes are there, so
/// both readings are tried and exactly one has to fit.
struct SeqState {
    enum Problem: Error { case layout(String) }

    /// What the cells of two states have to share for their rows to go into one.
    struct Layout: Codable, Equatable {
        struct Tensor: Codable, Equatable {
            var type: Int32
            var rowSize: Int
        }
        /// Each cell's record carries x, y and token (M-RoPE).
        var ext: Bool
        var rotationsK: UInt32
        var rotationsV: UInt32
        var keys: [Tensor]
        var values: [Tensor]

        fileprivate var recordSize: Int { ext ? 24 : 12 }
    }

    static let supportedBuild = 13468
    private static let magic: UInt32 = 0xaf14_3cd8
    /// Magic, sequence, streams, cells.
    private static let headSize = 16

    let layout: Layout
    let positions: [Int32]          // one per cell, in the blob's order
    /// The recurrent part, empty when there is none. Like every offset here, counted from the blob's first byte.
    let fixed: Range<Int>
    private let blob: Data
    /// Where each tensor's first row is, K then V.
    private let rows: [Int]

    /// `fixedBytes`: the size of the same sequence with LLAMA_STATE_SEQ_FLAGS_PARTIAL_ONLY, less its 8-byte head.
    init(_ blob: Data, fixedBytes: Int) throws(Problem) {
        guard fixedBytes >= 0, fixedBytes <= blob.count else { throw .layout("the fixed part is larger than the state") }
        let end = blob.count - fixedBytes
        var found: [(layout: Layout, positions: [Int32], rows: [Int])] = []
        var refusals: [String] = []
        for ext in [false, true] {
            do {
                found.append(try Self.parse(blob, end: end, ext: ext))
            } catch .layout(let why) {
                refusals.append(why)
            }
        }
        guard found.count == 1 else {
            throw .layout(found.isEmpty ? refusals.joined(separator: "; ") : "the state reads both with and without extra bytes")
        }
        (layout, positions, rows) = found[0]
        fixed = end..<blob.count
        self.blob = blob
    }

    /// The cells whose position lies in `range`: their head records, then each tensor's rows. In position order, cells of one
    /// position as they were, so that the bytes don't depend on where llama.cpp had put them. The records' sequence is written as
    /// 0, so that a state of the checkpoint's sequence cuts to the same bytes.
    func cut(_ range: Range<Int>) throws -> Data {
        let cells = positions.indices.filter { range.contains(Int(positions[$0])) }
            .sorted { (positions[$0], $0) < (positions[$1], $1) }
        // Neighbouring cells are copied in one go.
        var runs: [Range<Int>] = []
        for cell in cells {
            if let last = runs.last, last.upperBound == cell {
                runs[runs.count - 1] = last.lowerBound..<(cell + 1)
            } else {
                runs.append(cell..<(cell + 1))
            }
        }
        let tensors = layout.keys + layout.values
        return try Pages.data(cells.count * tensors.reduce(layout.recordSize) { $0 + $1.rowSize }) { out in
            var at = 0
            blob.withUnsafeBytes { bytes in
                func copy(from start: Int, size: Int) {
                    for run in runs {
                        let from = (start + run.lowerBound * size)..<(start + run.upperBound * size)
                        UnsafeMutableRawBufferPointer(rebasing: out[at...]).copyBytes(from: UnsafeRawBufferPointer(rebasing: bytes[from]))
                        at += from.count
                    }
                }
                copy(from: Self.headSize, size: layout.recordSize)
                for cell in 0..<cells.count {
                    out.storeBytes(of: 0, toByteOffset: (cell + 1) * layout.recordSize - 4, as: UInt32.self)
                }
                for (tensor, start) in zip(tensors, rows) { copy(from: start, size: tensor.rowSize) }
            }
        }
    }

    /// A blob `llama_state_seq_set_data` takes. `cuts` in position order.
    static func join(layout: Layout, cuts: [Data], fixed: Data) throws -> Data {
        let tensors = layout.keys + layout.values
        guard !layout.keys.isEmpty, layout.values.count <= layout.keys.count else { throw Problem.layout("wrong tensor count") }
        var stride = layout.recordSize
        for tensor in tensors {
            let (sum, overflow) = stride.addingReportingOverflow(tensor.rowSize)
            guard tensor.rowSize > 0, !overflow else { throw Problem.layout("impossible row size") }
            stride = sum
        }
        var cells = 0
        var parts: [(data: Data, cells: Int)] = []
        for cut in cuts {
            guard cut.count % stride == 0 else { throw Problem.layout("a piece does not hold whole cells") }
            let count = cut.count / stride
            // A damaged record would otherwise reach llama.cpp.
            for cell in 0..<count {
                let record = cell * layout.recordSize
                guard word(cut, record + 4) == 1, word(cut, record + layout.recordSize - 4) == 0 else {
                    throw Problem.layout("a cell is not one sequence's")
                }
            }
            cells += count
            parts.append((cut, count))
        }
        guard cells > 0, let total = UInt32(exactly: cells) else { throw Problem.layout("impossible cell count") }

        // The head and the counts take 32 bytes, each tensor's type and row size 12.
        return try Pages.data(32 + cells * stride + tensors.count * 12 + fixed.count) { out in
            var at = 0
            func add<T: FixedWidthInteger & BitwiseCopyable>(_ value: T) {
                out.storeBytes(of: value.littleEndian, toByteOffset: at, as: T.self)
                at += MemoryLayout<T>.size
            }
            func put(_ bytes: Data) {
                UnsafeMutableRawBufferPointer(rebasing: out[at...]).copyBytes(from: bytes)
                at += bytes.count
            }
            /// The next `size` bytes per cell of every cut, `offset` bytes per cell into it.
            func addRows(at offset: Int, size: Int) {
                for part in parts {
                    let start = part.data.startIndex + part.cells * offset
                    put(part.data[start..<(start + part.cells * size)])
                }
            }
            add(magic)
            add(Int32(0))  // the sequence, which the restore replaces with its own
            add(UInt32(1))
            add(total)
            addRows(at: 0, size: layout.recordSize)
            add(UInt32(0))
            add(UInt32(layout.keys.count))
            add(layout.rotationsK)
            add(layout.rotationsV)
            var offset = layout.recordSize
            for tensor in tensors {
                add(tensor.type)
                add(UInt64(tensor.rowSize))
                addRows(at: offset, size: tensor.rowSize)
                offset += tensor.rowSize
            }
            put(fixed)
        }
    }

    /// The 4 bytes at `offset` of `data`, which the caller has checked are there.
    private static func word(_ data: Data, _ offset: Int) -> UInt32 {
        UInt32(littleEndian: data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
    }

    /// The part before `end`, which it has to fill exactly.
    private static func parse(_ blob: Data, end: Int, ext: Bool) throws(Problem) -> (layout: Layout, positions: [Int32], rows: [Int]) {
        var offset = 0
        /// Moves past `count` bytes and returns where they start.
        func skip(_ count: Int) throws(Problem) -> Int {
            guard count >= 0, count <= end - offset else { throw .layout("the state ends early") }
            defer { offset += count }
            return offset
        }
        func u32() throws(Problem) -> UInt32 { word(blob, try skip(4)) }
        func i32() throws(Problem) -> Int32 { Int32(bitPattern: try u32()) }
        func u64() throws(Problem) -> UInt64 {
            let low = try u32()
            return UInt64(low) | UInt64(try u32()) << 32
        }

        guard try u32() == magic else { throw .layout("not a saved sequence") }
        let sequence = try i32()
        guard try u32() == 1 else { throw .layout("more than one stream") }
        let cells = Int(try u32())
        var layout = Layout(ext: ext, rotationsK: 0, rotationsV: 0, keys: [], values: [])
        guard cells > 0, cells <= (end - offset) / layout.recordSize else { throw .layout("impossible cell count") }
        var positions: [Int32] = []
        positions.reserveCapacity(cells)
        for _ in 0..<cells {
            positions.append(try i32())
            guard try u32() == 1 else { throw .layout("a cell of several sequences") }
            if ext { _ = try skip(12) }
            guard try i32() == sequence else { throw .layout("a cell of another sequence") }
        }
        guard try u32() == 0 else { throw .layout("transposed values") }
        let layers = Int(try u32())
        layout.rotationsK = try u32()
        layout.rotationsV = try u32()
        guard layers > 0 else { throw .layout("no layers") }

        var rows: [Int] = []
        func tensor() throws(Problem) -> Layout.Tensor {
            let type = try i32()
            guard let size = Int(exactly: try u64()), size > 0 else { throw .layout("impossible row size") }
            let (total, overflow) = size.multipliedReportingOverflow(by: cells)
            guard !overflow else { throw .layout("impossible row size") }
            rows.append(try skip(total))
            return Layout.Tensor(type: type, rowSize: size)
        }
        // Every round takes at least 12 bytes, so a wild layer count ends with the bytes.
        for _ in 0..<layers { layout.keys.append(try tensor()) }
        while offset < end {
            guard layout.values.count < layers else { throw .layout("more value tensors than layers") }
            layout.values.append(try tensor())
        }
        return (layout, positions, rows)
    }
}

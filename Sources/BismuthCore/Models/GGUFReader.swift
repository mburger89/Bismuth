import Foundation

public enum GGUFError: Error, Equatable {
    case notGGUF
    case unsupportedVersion(UInt32)
    case truncated
    case missingKey(String)
}

/// Reads GGUF metadata (header and key/value section only) in pure Swift. Tensors are never read.
public enum GGUFReader {
    public static func read(url: URL) throws -> GGUFInfo {
        let (values, size) = try readValues(url: url, stopAt: nil)
        return try build(values, fileSize: Int64(size))
    }

    /// Just `general.architecture`: stops reading at that key. Works for any GGUF, including a projector, which has none
    /// of the text-model keys `read` requires.
    public static func architecture(url: URL) throws -> String {
        let (values, _) = try readValues(url: url, stopAt: "general.architecture")
        guard let name = values["general.architecture"]?.stringValue else { throw GGUFError.missingKey("general.architecture") }
        return name
    }

    private static func readValues(url: URL, stopAt: String?) throws -> ([String: Value], UInt64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        var input = BufferedInput(handle: handle, fileSize: size)

        guard let magic = try? input.bytes(4), magic == [0x47, 0x47, 0x55, 0x46] else { throw GGUFError.notGGUF }
        let version = try input.uint32()
        guard version == 2 || version == 3 else { throw GGUFError.unsupportedVersion(version) }
        _ = try input.uint64()  // tensor count
        let kvCount = try input.uint64()

        var values: [String: Value] = [:]
        var index: UInt64 = 0
        while index < kvCount {
            let key = try input.string()
            let type = try input.uint32()
            values[key] = try readValue(type: type, input: &input)
            if key == stopAt { break }
            index += 1
        }
        return (values, size)
    }

    // MARK: - Values

    enum Value {
        case int(Int)
        case float(Double)
        case bool(Bool)
        case string(String)
        case ints([Int])
        case skipped

        var intValue: Int? {
            if case .int(let value) = self { return value }
            return nil
        }
        var stringValue: String? {
            if case .string(let value) = self { return value }
            return nil
        }
    }

    private static let maxStringBytes: UInt64 = 8 << 20
    private static let maxIntArray: UInt64 = 4096

    private static func fixedSize(_ type: UInt32) -> Int? {
        switch type {
        case 0, 1, 7: return 1
        case 2, 3: return 2
        case 4, 5, 6: return 4
        case 10, 11, 12: return 8
        default: return nil
        }
    }

    private static func readValue(type: UInt32, input: inout BufferedInput) throws -> Value {
        switch type {
        case 0: return .int(Int(try input.bytes(1)[0]))
        case 1: return .int(Int(Int8(bitPattern: try input.bytes(1)[0])))
        case 2: return .int(Int(try input.uint16()))
        case 3: return .int(Int(Int16(bitPattern: try input.uint16())))
        case 4: return .int(Int(try input.uint32()))
        case 5: return .int(Int(Int32(bitPattern: try input.uint32())))
        case 6: return .float(Double(Float(bitPattern: try input.uint32())))
        case 7: return .bool(try input.bytes(1)[0] != 0)
        case 8:
            let length = try input.uint64()
            if length > maxStringBytes {
                try input.skip(length)
                return .skipped
            }
            return .string(String(decoding: try input.bytes(Int(length)), as: UTF8.self))
        case 9: return try readArray(input: &input, depth: 0)
        case 10:
            let raw = try input.uint64()
            return .int(Int(clamping: raw))
        case 11: return .int(Int(Int64(bitPattern: try input.uint64())))
        case 12: return .float(Double(bitPattern: try input.uint64()))
        default: throw GGUFError.truncated
        }
    }

    private static let maxArrayDepth = 16

    private static func readArray(input: inout BufferedInput, depth: Int) throws -> Value {
        let elementType = try input.uint32()
        let count = try input.uint64()
        if elementType == 9 {
            // Nested arrays are walked recursively (depth-limited) and discarded.
            guard depth < maxArrayDepth else { throw GGUFError.truncated }
            var remaining = count
            while remaining > 0 {
                _ = try readArray(input: &input, depth: depth + 1)
                remaining -= 1
            }
            return .skipped
        }
        if elementType == 8 {
            var remaining = count
            while remaining > 0 {
                try input.skip(try input.uint64())
                remaining -= 1
            }
            return .skipped
        }
        guard let width = fixedSize(elementType) else { throw GGUFError.truncated }
        let isInteger = elementType != 6 && elementType != 12 && elementType != 7
        if isInteger && count <= maxIntArray {
            var result: [Int] = []
            result.reserveCapacity(Int(count))
            for _ in 0..<count {
                if let item = try readValue(type: elementType, input: &input).intValue { result.append(item) }
            }
            return .ints(result)
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: UInt64(width))
        if overflow { throw GGUFError.truncated }
        try input.skip(bytes)
        return .skipped
    }

    // MARK: - Mapping

    private static func build(_ values: [String: Value], fileSize: Int64) throws -> GGUFInfo {
        guard let architecture = values["general.architecture"]?.stringValue else {
            throw GGUFError.missingKey("general.architecture")
        }
        func scalar(_ suffix: String) -> Int? {
            switch values["\(architecture).\(suffix)"] {
            case .int(let value): return value
            case .ints(let list): return list.max()
            default: return nil
            }
        }
        func required(_ suffix: String) throws -> Int {
            guard let value = scalar(suffix) else { throw GGUFError.missingKey("\(architecture).\(suffix)") }
            return value
        }
        let headCount = try required("attention.head_count")
        let headCountKV: [Int]
        switch values["\(architecture).attention.head_count_kv"] {
        case .int(let value): headCountKV = [value]
        case .ints(let list): headCountKV = list
        default: headCountKV = [headCount]
        }
        var fileType: UInt32?
        if let raw = values["general.file_type"]?.intValue, raw >= 0 { fileType = UInt32(truncatingIfNeeded: raw) }
        return GGUFInfo(
            architecture: architecture,
            name: values["general.name"]?.stringValue,
            fileType: fileType,
            blockCount: try required("block_count"),
            contextLength: try required("context_length"),
            embeddingLength: try required("embedding_length"),
            headCount: headCount,
            headCountKV: headCountKV,
            keyLength: scalar("attention.key_length"),
            valueLength: scalar("attention.value_length"),
            expertCount: scalar("expert_count"),
            expertUsedCount: scalar("expert_used_count"),
            chatTemplate: values["tokenizer.chat_template"]?.stringValue,
            fileSize: fileSize
        )
    }
}

/// Forward-only buffered reader; skipping seeks past large payloads instead of reading them.
struct BufferedInput {
    private let handle: FileHandle
    private let fileSize: UInt64
    private var buffer: [UInt8] = []
    private var position = 0
    private var bufferStart: UInt64 = 0
    private let chunk = 256 * 1024

    init(handle: FileHandle, fileSize: UInt64) {
        self.handle = handle
        self.fileSize = fileSize
    }

    private var offset: UInt64 { bufferStart + UInt64(position) }

    mutating func bytes(_ count: Int) throws -> [UInt8] {
        guard count >= 0, UInt64(count) <= fileSize - min(offset, fileSize) else { throw GGUFError.truncated }
        var result: [UInt8] = []
        result.reserveCapacity(count)
        while result.count < count {
            if position >= buffer.count { try refill() }
            let take = min(count - result.count, buffer.count - position)
            result.append(contentsOf: buffer[position..<position + take])
            position += take
        }
        return result
    }

    mutating func skip(_ count: UInt64) throws {
        guard count <= fileSize - min(offset, fileSize) else { throw GGUFError.truncated }
        let target = offset + count
        if target <= bufferStart + UInt64(buffer.count) {
            position = Int(target - bufferStart)
        } else {
            try handle.seek(toOffset: target)
            buffer = []
            position = 0
            bufferStart = target
        }
    }

    private mutating func refill() throws {
        let start = bufferStart + UInt64(buffer.count)
        try handle.seek(toOffset: start)
        guard let data = try handle.read(upToCount: chunk), !data.isEmpty else { throw GGUFError.truncated }
        buffer = [UInt8](data)
        bufferStart = start
        position = 0
    }

    mutating func uint16() throws -> UInt16 {
        let raw = try bytes(2)
        return UInt16(raw[0]) | UInt16(raw[1]) << 8
    }

    mutating func uint32() throws -> UInt32 {
        let raw = try bytes(4)
        return raw.enumerated().reduce(UInt32(0)) { $0 | UInt32($1.element) << (8 * UInt32($1.offset)) }
    }

    mutating func uint64() throws -> UInt64 {
        let raw = try bytes(8)
        return raw.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
    }

    mutating func string() throws -> String {
        let length = try uint64()
        guard length <= 1 << 20 else { throw GGUFError.truncated }
        return String(decoding: try bytes(Int(length)), as: UTF8.self)
    }
}

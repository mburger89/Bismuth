import Foundation

/// Writes synthetic GGUF files (header and key/value section only).
enum GGUFFixture {
    enum Value {
        case u32(UInt32)
        case u64(UInt64)
        case f32(Float)
        case i32(Int32)
        case string(String)
        case u32Array([UInt32])
        case stringArray([String])
        /// Array of arrays of u32 (element type 9).
        case nestedU32Arrays([[UInt32]])
        /// Verbatim: value type id, then the payload bytes exactly as given (for hostile-length cases).
        case raw(UInt32, Data)
    }

    static func write(to url: URL, kv: [(String, Value)], version: UInt32 = 3, padding: Int = 0,
                      tensors: [(name: String, offset: UInt64)] = [], dataBytes: UInt64 = 0) throws {
        var data = Data("GGUF".utf8)
        data.append(le(version))
        data.append(le(UInt64(tensors.count)))
        data.append(le(UInt64(kv.count)))
        for (key, value) in kv {
            data.append(str(key))
            switch value {
            case .u32(let number): data.append(le(UInt32(4))); data.append(le(number))
            case .u64(let number): data.append(le(UInt32(10))); data.append(le(number))
            case .f32(let number): data.append(le(UInt32(6))); data.append(le(number.bitPattern))
            case .i32(let number): data.append(le(UInt32(5))); data.append(le(number))
            case .string(let text): data.append(le(UInt32(8))); data.append(str(text))
            case .u32Array(let list):
                data.append(le(UInt32(9))); data.append(le(UInt32(4))); data.append(le(UInt64(list.count)))
                for item in list { data.append(le(item)) }
            case .stringArray(let list):
                data.append(le(UInt32(9))); data.append(le(UInt32(8))); data.append(le(UInt64(list.count)))
                for item in list { data.append(str(item)) }
            case .nestedU32Arrays(let lists):
                data.append(le(UInt32(9))); data.append(le(UInt32(9))); data.append(le(UInt64(lists.count)))
                for list in lists {
                    data.append(le(UInt32(4))); data.append(le(UInt64(list.count)))
                    for item in list { data.append(le(item)) }
                }
            case .raw(let type, let payload): data.append(le(type)); data.append(payload)
            }
        }
        for tensor in tensors {
            data.append(str(tensor.name)); data.append(le(UInt32(1))); data.append(le(UInt64(1)))
            data.append(le(UInt32(0))); data.append(le(tensor.offset))
        }
        data.append(Data(count: padding))
        if dataBytes > 0 { data.append(Data(count: (32 - data.count % 32) % 32)) }
        try data.write(to: url)
        if dataBytes > 0 {  // sparse tensor data after the aligned header
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(data.count) + dataBytes)
            try handle.close()
        }
    }

    /// A valid qwen-style KV set.
    static func qwenKV(headCountKV: Value = .u32(4)) -> [(String, Value)] {
        [
            ("general.architecture", .string("qwen3moe")),
            ("general.name", .string("Qwen3 Test")),
            ("general.file_type", .u32(15)),
            ("tokenizer.ggml.tokens", .stringArray(["a", "bb", "ccc"])),
            ("qwen3moe.block_count", .u32(48)),
            ("qwen3moe.context_length", .u32(262_144)),
            ("qwen3moe.embedding_length", .u32(2048)),
            ("qwen3moe.attention.head_count", .u32(32)),
            ("qwen3moe.attention.head_count_kv", headCountKV),
            ("qwen3moe.attention.key_length", .u32(128)),
            ("qwen3moe.expert_count", .u32(128)),
            ("qwen3moe.expert_used_count", .u32(8)),
            ("tokenizer.chat_template", .string("{% for m in messages %}<|im_start|>{{ m.role }}{% endfor %}")),
        ]
    }

    static func le<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    private static func str(_ text: String) -> Data {
        var data = le(UInt64(text.utf8.count))
        data.append(Data(text.utf8))
        return data
    }
}

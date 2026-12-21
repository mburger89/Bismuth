import Foundation

enum MLXFixture {
    private static func writeJSON(_ object: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    private static func sparse(_ url: URL, size: Int64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(size))
        try handle.close()
    }

    /// A model folder: config.json from `config`, tokenizer.json ("{}"), tokenizer_config.json from `tokenizer`, and each
    /// weight as a sparse file of that size (FileHandle.truncate, as GGUFWriter does).
    static func writeFolder(_ folder: URL, config: [String: Any], tokenizer: [String: Any] = ["eos_token": "<|im_end|>"],
                            template: String? = "{{ messages }}", weights: [String: Int64] = ["model.safetensors": 1_000_000]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try writeJSON(config, to: folder.appendingPathComponent("config.json"))
        try Data("{}".utf8).write(to: folder.appendingPathComponent("tokenizer.json"))
        try writeJSON(tokenizer, to: folder.appendingPathComponent("tokenizer_config.json"))
        if let template { try Data(template.utf8).write(to: folder.appendingPathComponent("chat_template.jinja")) }
        for (name, size) in weights { try sparse(folder.appendingPathComponent(name), size: size) }
    }

    /// A safetensors file with a real header naming `tensors` and no tensor data, or a raw header length field when `rawLength` is set.
    static func writeSafetensors(_ url: URL, tensors: [String], rawLength: UInt64? = nil) throws {
        var header: [String: Any] = [:]
        for name in tensors { header[name] = ["dtype": "F16", "shape": [1], "data_offsets": [0, 0]] as [String: Any] }
        let json = try JSONSerialization.data(withJSONObject: header)
        var length = rawLength ?? UInt64(json.count)
        var data = Data(bytes: &length, count: 8)
        data.append(json)
        try data.write(to: url)
    }

    /// A weight index naming `tensors`, all in model.safetensors.
    static func writeIndex(_ folder: URL, tensors: [String]) throws {
        var map: [String: String] = [:]
        for name in tensors { map[name] = "model.safetensors" }
        try writeJSON(["weight_map": map], to: folder.appendingPathComponent("model.safetensors.index.json"))
    }

    /// A qwen3_vl-shaped config that names a vision tower.
    nonisolated(unsafe) static let visionConfig: [String: Any] = [
        "model_type": "qwen3_vl", "num_hidden_layers": 4, "num_key_value_heads": 2, "hidden_size": 256,
        "num_attention_heads": 4, "vision_config": ["depth": 2] as [String: Any],
    ]
    static let visionTensors = ["model.vision_tower.blocks.0.w", "model.language_model.layers.0.w"]

    /// A folder that can see: a vision config, a processor file and a weight file whose header names a vision tower.
    static func writeSightedFolder(_ folder: URL) throws {
        try writeFolder(folder, config: visionConfig, weights: [:])
        try writeSafetensors(folder.appendingPathComponent("model.safetensors"), tensors: visionTensors)
        try Data("{}".utf8).write(to: folder.appendingPathComponent("preprocessor_config.json"))
    }

    /// An HF cache repo: blobs/<n>, snapshots/<hash>/<file> as relative symlinks into blobs, refs/main = `main` when given.
    static func writeHFRepo(root: URL, org: String, repo: String, snapshots: [String], main: String?,
                            config: [String: Any], weights: [String: Int64] = ["model.safetensors": 1_000_000],
                            extraFiles: [String: [String: Any]] = [:], tensorNames: [String]? = nil) throws {
        let fm = FileManager.default
        let dir = root.appendingPathComponent(org.isEmpty ? "models--\(repo)" : "models--\(org)--\(repo)")
        let blobs = dir.appendingPathComponent("blobs")
        try fm.createDirectory(at: blobs, withIntermediateDirectories: true)
        var counter = 0
        func blob(_ write: (URL) throws -> Void) throws -> String {
            counter += 1
            try write(blobs.appendingPathComponent("blob\(counter)"))
            return "blob\(counter)"
        }
        for hash in snapshots {
            let snap = dir.appendingPathComponent("snapshots/\(hash)")
            try fm.createDirectory(at: snap, withIntermediateDirectories: true)
            func link(_ name: String, _ write: (URL) throws -> Void) throws {
                let target = try blob(write)
                try fm.createSymbolicLink(atPath: snap.appendingPathComponent(name).path,
                                          withDestinationPath: "../../blobs/\(target)")
            }
            try link("config.json") { try writeJSON(config, to: $0) }
            try link("tokenizer.json") { try Data("{}".utf8).write(to: $0) }
            try link("tokenizer_config.json") { try writeJSON(["eos_token": "<|im_end|>"], to: $0) }
            for (name, object) in extraFiles { try link(name) { try writeJSON(object, to: $0) } }
            for (name, size) in weights {
                try link(name) { if let tensorNames { try writeSafetensors($0, tensors: tensorNames) } else { try sparse($0, size: size) } }
            }
        }
        if let main {
            try fm.createDirectory(at: dir.appendingPathComponent("refs"), withIntermediateDirectories: true)
            try Data(main.utf8).write(to: dir.appendingPathComponent("refs/main"))
        }
    }

    /// Qwen3.5-4B's shape: model_type qwen3_5, text_config qwen3_5_text, 32 layers (3 linear + 1 full, ×8), 4 KV heads,
    /// head_dim 256, hidden 2560, 16 heads, max_position_embeddings 262144.
    nonisolated(unsafe) static let qwen35Config: [String: Any] = [
        "model_type": "qwen3_5",
        "text_config": [
            "model_type": "qwen3_5_text",
            "num_hidden_layers": 32,
            "layer_types": (0..<32).map { ($0 + 1) % 4 == 0 ? "full_attention" : "linear_attention" },
            "num_key_value_heads": 4,
            "head_dim": 256,
            "hidden_size": 2560,
            "num_attention_heads": 16,
            "max_position_embeddings": 262_144,
        ] as [String: Any],
    ]
}

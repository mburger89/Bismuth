import Foundation

/// What Bismuth reads from an MLX model folder (config.json, tokenizer files, weight files) without loading MLX.
public struct MLXFolderInfo: Sendable, Equatable {
    public var modelType: String
    public var info: GGUFInfo
    public var chatTemplate: String?
    /// "" when none.
    public var bosToken: String
    /// "" when none.
    public var eosToken: String
    /// "Missing weight file <name>" when a weight file the folder lists is not there.
    public var missingWeights: String?
    /// Non-nil when the folder can see pictures: its vision weights are in the folder and Bismuth knows the family's marker.
    public var vision: MLXVisionFamily? = nil
}

public enum MLXFolder {
    /// The model_types mlx-swift-lm 3.33 can load (LLMTypeRegistry and VLMTypeRegistry keys), copied from
    /// Libraries/MLXLLM/LLMModelFactory.swift and Libraries/MLXVLM/VLMModelFactory.swift in the Plexus checkout.
    public static let supportedModelTypes: Set<String> = [
        "acereason", "afmoe", "apertus", "baichuan_m1", "bailing_moe", "bitnet", "cohere", "deepseek_v2",
        "deepseek_v3", "diffusion_gemma", "ernie4_5", "exaone4", "falcon_h1", "fastvlm", "gemma", "gemma2", "gemma3",
        "gemma3_text", "gemma3n", "gemma4", "gemma4_text", "gemma4_unified", "glm_ocr", "glm4", "glm4_moe",
        "glm4_moe_lite", "gpt_oss", "granite", "granitemoehybrid", "helium", "hunyuan_v1_dense", "idefics3",
        "internlm2", "jamba", "lfm2", "lfm2_moe", "lfm2_vl", "lfm2-vl", "lfm3", "lille-130m", "llama", "llava_qwen2",
        "mamba2", "mellum", "mimo", "mimo_v2_flash", "minicpm", "minimax", "mistral", "mistral3", "mixtral",
        "muse_glimmer", "nanbeige", "nanochat", "nemotron_h", "nemotron_h_puzzle", "nemotron_labs_diffusion",
        "olmo2", "olmo3", "olmoe", "openelm", "phi", "phi3", "phimoe", "pixtral",
        "prism_hadamard_qwen35", "qwen2", "qwen2_5_vl", "qwen2_vl", "qwen3", "qwen3_5", "qwen3_5_moe",
        "qwen3_5_text", "qwen3_8", "qwen3_8_moe", "qwen3_8_text", "qwen3_moe", "qwen3_next", "qwen3_vl",
        "qwen3_vl_moe", "smollm3", "smolvlm", "starcoder2",
    ]

    /// nil unless `folder` is an MLX model folder Bismuth can run. Follows symlinks.
    public static func read(_ folder: URL) -> MLXFolderInfo? {
        let fm = FileManager.default
        guard let config = json(folder.appendingPathComponent("config.json")),
              let modelType = config["model_type"] as? String, supportedModelTypes.contains(modelType),
              fm.fileExists(atPath: folder.appendingPathComponent("tokenizer.json").path),
              let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return nil }
        let weightNames = names.filter { $0.hasSuffix(".safetensors") }.sorted()
        guard !weightNames.isEmpty else { return nil }

        let text = config["text_config"] as? [String: Any]
        func value(_ key: String) -> Any? { text?[key] ?? config[key] }
        // Third-party JSON: only finite, sane values count, so a hostile number can never trap or allocate wildly.
        func int(_ key: String) -> Int? {
            guard let n = number(value(key)), n >= 0, n <= 10_000_000 else { return nil }
            return Int(n)
        }

        let tokenizer = json(folder.appendingPathComponent("tokenizer_config.json")) ?? [:]
        guard let layers = int("num_hidden_layers"), layers > 0, layers <= 100_000 else { return nil }
        let hidden = int("hidden_size") ?? 0
        let heads = int("num_attention_heads") ?? 0
        let kvHeads = int("num_key_value_heads")
        let headDim = int("head_dim") ?? (heads > 0 ? hidden / heads : nil)

        let headCountKV: [Int]
        if let types = value("layer_types") as? [String] {
            headCountKV = types.map { $0 == "full_attention" ? (kvHeads ?? heads) : 0 }
        } else if let interval = int("full_attention_interval"), interval > 0 {
            headCountKV = (0..<layers).map { ($0 + 1) % interval == 0 ? (kvHeads ?? heads) : 0 }
        } else {
            headCountKV = Array(repeating: kvHeads ?? heads, count: layers)
        }

        var context = int("max_position_embeddings")
        if context == nil, let max = number(tokenizer["model_max_length"]), max >= 0, max < 10_000_000 { context = Int(max) }

        var size: Int64 = 0
        var statted: [String] = []
        var dangling: [String] = []
        for name in weightNames {
            var st = stat()
            if stat(folder.appendingPathComponent(name).path, &st) == 0 {
                size += Int64(st.st_size)
                statted.append(name)
            } else {
                dangling.append(name)
            }
        }
        var missing: String?
        if let index = json(folder.appendingPathComponent("model.safetensors.index.json")),
           let map = index["weight_map"] as? [String: String] {
            missing = Set(map.values).sorted().first { !exists(folder.appendingPathComponent($0)) }
        }
        if missing == nil, statted.isEmpty { missing = dangling.first }

        let template = chatTemplate(folder: folder, tokenizer: tokenizer)
        let generation = json(folder.appendingPathComponent("generation_config.json")) ?? [:]
        let sampling = FileSampling.sanitised(
            temperature: number(generation["temperature"]), topP: number(generation["top_p"]),
            topK: number(generation["top_k"]), minP: number(generation["min_p"]),
            presence: number(generation["presence_penalty"]))
        let info = GGUFInfo(
            architecture: modelType, name: nil, fileType: nil, blockCount: layers, contextLength: context ?? 8192,
            embeddingLength: hidden, headCount: heads, headCountKV: headCountKV, keyLength: headDim, valueLength: headDim,
            expertCount: int("num_experts") ?? int("num_local_experts") ?? int("n_routed_experts"),
            expertUsedCount: int("num_experts_per_tok"), chatTemplate: template, fileSize: size,
            sampling: sampling)
        return MLXFolderInfo(modelType: modelType, info: info, chatTemplate: template,
                             bosToken: token(tokenizer["bos_token"]), eosToken: token(tokenizer["eos_token"]),
                             missingWeights: missing.map { "Missing weight file \($0)" },
                             vision: vision(folder: folder, modelType: modelType, config: config, weightNames: weightNames))
    }

    private static let visionWeightMarkers = ["vision_tower", "vision_model", "vision_encoder", "vision_embedder", "visual."]
    /// The largest safetensors header Bismuth will read; real ones are well under a megabyte.
    private static let maxHeaderBytes: UInt64 = 64 << 20

    /// The family when `folder` can see: a known `model_type`, a `vision_config`, a processor file and vision weights.
    private static func vision(folder: URL, modelType: String, config: [String: Any], weightNames: [String]) -> MLXVisionFamily? {
        guard let family = MLXVisionFamily.family(for: modelType), config["vision_config"] is [String: Any] else { return nil }
        guard exists(folder.appendingPathComponent("preprocessor_config.json"))
                || exists(folder.appendingPathComponent("processor_config.json")) else { return nil }
        func hasVision(_ names: some Sequence<String>) -> Bool {
            names.contains { name in visionWeightMarkers.contains { name.contains($0) } }
        }
        if let index = json(folder.appendingPathComponent("model.safetensors.index.json")),
           let map = index["weight_map"] as? [String: Any] {
            return hasVision(map.keys) ? family : nil
        }
        return weightNames.contains { hasVision(tensorNames(folder.appendingPathComponent($0))) } ? family : nil
    }

    /// The tensor names in a safetensors header: 8 bytes of little-endian length, then that much JSON. Never reads tensor
    /// data; an impossible length (zero, past the file's end, over 64 MiB) or unreadable header gives no names.
    static func tensorNames(_ file: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return [] }
        defer { try? handle.close() }
        var st = stat()
        guard fstat(handle.fileDescriptor, &st) == 0, st.st_size >= 8,
              let lengthBytes = try? handle.read(upToCount: 8), lengthBytes.count == 8 else { return [] }
        let length = lengthBytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
        guard length > 0, length <= maxHeaderBytes, length <= UInt64(st.st_size) - 8,
              let header = try? handle.read(upToCount: Int(length)), header.count == Int(length),
              let object = (try? JSONSerialization.jsonObject(with: header)) as? [String: Any] else { return [] }
        return Array(object.keys)
    }

    /// The `model_type` of `folder` when it is a folder of `.safetensors` weights whose type Bismuth can't run; nil otherwise.
    public static func unsupportedModelType(_ folder: URL) -> String? {
        guard let config = json(folder.appendingPathComponent("config.json")),
              let modelType = config["model_type"] as? String, !supportedModelTypes.contains(modelType),
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              names.contains(where: { $0.hasSuffix(".safetensors") }) else { return nil }
        return modelType
    }

    private static func exists(_ url: URL) -> Bool {
        var st = stat()
        return stat(url.path, &st) == 0
    }

    private static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    private static func token(_ value: Any?) -> String {
        if let s = value as? String { return s }
        if let o = value as? [String: Any], let s = o["content"] as? String { return s }
        return ""
    }

    private static func chatTemplate(folder: URL, tokenizer: [String: Any]) -> String? {
        if let text = try? String(contentsOf: folder.appendingPathComponent("chat_template.jinja"), encoding: .utf8) { return text }
        if let s = tokenizer["chat_template"] as? String { return s }
        if let list = tokenizer["chat_template"] as? [[String: Any]] {
            let named = list.first { ($0["name"] as? String) == "default" } ?? list.first
            return named?["template"] as? String
        }
        return nil
    }
}

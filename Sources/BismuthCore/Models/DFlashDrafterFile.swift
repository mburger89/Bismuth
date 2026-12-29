import Foundation

/// A DFlash 2 drafter Bismuth knows how to fetch: a small separate model that guesses the next few tokens for one model.
public struct KnownDrafter: Sendable, Equatable {
    public var url: URL
    public var bytes: Int
    public var sha256: String
    /// The name it has in Bismuth's `Drafters/`.
    public var fileName: String

    public init(url: URL, bytes: Int, sha256: String, fileName: String) {
        self.url = url
        self.bytes = bytes
        self.sha256 = sha256
        self.fileName = fileName
    }

    /// The makers' own file (Apache 2.0) at a fixed revision. One file serves every Qwen3.8 27B on the Mac.
    public static let qwen38_27B = KnownDrafter(
        // The fallback is never used: the literal is a valid URL (a test reads it back).
        url: URL(string: "https://huggingface.co/incoai/Qwen3.8-27B-DFlash2-GGUF/resolve/"
                 + "144eb06583b4fb0b6e54bc814b16a206a240f4d2/Qwen3.8-27B-DFlash2-Q4_K_M.gguf") ?? URL(fileURLWithPath: "/"),
        bytes: 1_143_006_816,
        sha256: "d169ad335929adc0d77e10e2523f968f3e75f547637ad739b0a137ccde111b5f",
        fileName: "Qwen3.8-27B-DFlash2-Q4_K_M.gguf")

    /// The drafter for `entry`, nil when Bismuth knows none. The name is needed because Qwen3.5 27B may have the same shape.
    public static func matching(_ entry: ModelEntry) -> KnownDrafter? {
        // 64 layers, and the MTP layer on top when the file has it: `block_count` counts that one too. The engine checks the
        // layers and the vocabulary itself.
        guard entry.format == .gguf, let info = entry.info, info.architecture == "qwen35", info.embeddingLength == 5120,
              (64...65).contains(info.blockCount) else { return nil }
        let names = [info.name, entry.fileURL.lastPathComponent, entry.displayName].compactMap { $0 }
        let named = names.contains { name in
            let plain = name.lowercased().filter { !" -_".contains($0) }
            return plain.contains("qwen3.8") && plain.contains("27b")
        }
        return named ? qwen38_27B : nil
    }
}

import CryptoKit
import Foundation

/// What a saved state depends on. Saves of one key are kept in the folder `name`.
public struct SaveKey: Sendable, Equatable {
    public let name: String

    /// Files count by path, size and date, so another model put under the same name gets another key; a split model by
    /// every part, a missing one as missing. `contextLength` is given only for models that work differently at different
    /// lengths.
    public static func make(model: URL, kvCache: KVCacheType, build: String, drafter: URL?, projector: URL?,
                            contextLength: Int?) throws -> SaveKey {
        func file(_ url: URL?) throws -> [String] {
            guard let url else { return ["-"] }
            // `stat` follows links; FileManager's attributes would describe the link itself.
            var info = stat()
            guard stat(url.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            return [url.path, String(info.st_size), "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"]
        }
        var fields = [String(SavedChatStore.formatVersion), kvCache.rawValue, build, contextLength.map(String.init) ?? "-"]
        fields += try file(model)
        for part in ModelCatalog.shardURLs(of: model, existing: false)?.dropFirst() ?? [] {
            fields += (try? file(part)) ?? [part.path, "missing"]
        }
        for url in [drafter, projector] { fields += try file(url) }
        // Each with its length, so that no two lists read the same.
        let text = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SaveKey(name: SHA256.hash(data: Data(text.utf8)).hex)
    }
}

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

import CryptoKit
import Foundation

public enum RemoteSocketPath {
    /// A Unix socket path must fit in `sockaddr_un.sun_path` (104 bytes including the terminator).
    static let maxPathBytes = 103

    public static func url(dataDirectory: URL, temporaryDirectory: URL) -> URL {
        let direct = dataDirectory.appendingPathComponent("control.sock")
        if direct.path.utf8.count <= maxPathBytes { return direct }
        let digest = SHA256.hash(data: Data(dataDirectory.path.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(12)
        return temporaryDirectory.appendingPathComponent("bismuth-\(hex).sock")
    }
}

import Foundation

/// What the Mac shows (as a QR code or link) so a phone can find it and pair.
public struct PairingInvite: Codable, Sendable, Equatable {
    public static let scheme = "bismuth-pair://"

    public var host: String
    public var addresses: [String]
    public var port: UInt16
    public var macName: String
    public var code: String
    public var minVersion: Int
    public var maxVersion: Int

    public init(host: String, addresses: [String], port: UInt16, macName: String, code: String,
                minVersion: Int, maxVersion: Int) {
        self.host = host
        self.addresses = addresses
        self.port = port
        self.macName = macName
        self.code = code
        self.minVersion = minVersion
        self.maxVersion = maxVersion
    }

    /// `bismuth-pair://` followed by the JSON as unpadded base64url.
    public func link() -> String {
        let json = (try? JSONEncoder().encode(self)) ?? Data()
        let base64 = json.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return Self.scheme + base64
    }

    /// Accepts base64url with or without padding; any other scheme or bad JSON gives nil.
    public init?(link: String) {
        guard link.hasPrefix(Self.scheme) else { return nil }
        var base64 = link.dropFirst(Self.scheme.count)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64),
              let invite = try? JSONDecoder().decode(PairingInvite.self, from: data) else { return nil }
        self = invite
    }
}

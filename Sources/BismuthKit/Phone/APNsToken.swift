import BismuthCore
import CryptoKit
import Foundation

/// The provider token APNs wants: a JWT signed ES256 with the developer account's `.p8` key, reused for 50 minutes
/// (Apple allows between 20 and 60).
struct APNsToken {
    static let lifetime: TimeInterval = 50 * 60

    private let key: P256.Signing.PrivateKey
    private let keyID: String
    private let teamID: String
    private let now: () -> Date
    private var cached: (token: String, issuedAt: Date)?

    init(keyPEM: String, keyID: String, teamID: String, now: @escaping () -> Date = Date.init) throws {
        key = try P256.Signing.PrivateKey(pemRepresentation: keyPEM)
        self.keyID = keyID
        self.teamID = teamID
        self.now = now
    }

    /// The signed token, made again once the cached one is 50 minutes old.
    mutating func bearer() -> String {
        let current = now()
        if let cached, current.timeIntervalSince(cached.issuedAt) < Self.lifetime, current >= cached.issuedAt { return cached.token }
        let token = sign(issuedAt: current)
        if !token.isEmpty { cached = (token, current) }
        return token
    }

    private func sign(issuedAt: Date) -> String {
        let header = Self.json(["alg": "ES256", "kid": keyID])
        let claims = Self.json(["iss": teamID, "iat": Int(issuedAt.timeIntervalSince1970)])
        let input = Self.base64URL(header) + "." + Self.base64URL(claims)
        // The raw r||s form is what JWS ES256 wants (not DER).
        guard let signature = try? key.signature(for: Data(input.utf8)).rawRepresentation else {
            BismuthLog.logger(.chat).error("an APNs token could not be signed")
            return ""
        }
        return input + "." + Self.base64URL(signature)
    }

    private static func json(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

import Foundation

/// What the user chose for the iPhone companion, kept in `phone-settings.json`. The APNs signing key itself lives in
/// the Keychain; only its identifiers are here.
public struct PhoneSettings: Codable, Sendable, Equatable {
    public var enabled = false
    public var apnsKeyID: String?
    public var apnsTeamID: String?

    public init(enabled: Bool = false, apnsKeyID: String? = nil, apnsTeamID: String? = nil) {
        self.enabled = enabled
        self.apnsKeyID = apnsKeyID
        self.apnsTeamID = apnsTeamID
    }
}

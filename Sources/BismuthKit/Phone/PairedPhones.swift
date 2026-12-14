import BismuthCore
import Foundation
import Observation

public struct PairedPhone: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var pairedAt: Date
    public var topic: String
    public var pushToken: String?
    public var pushEnvironment: PushEnvironment?

    public init(id: UUID, name: String, pairedAt: Date, topic: String, pushToken: String? = nil,
                pushEnvironment: PushEnvironment? = nil) {
        self.id = id
        self.name = name
        self.pairedAt = pairedAt
        self.topic = topic
        self.pushToken = pushToken
        self.pushEnvironment = pushEnvironment
    }
}

/// The phones that have paired, in `phones.json`. Each phone's device key lives in the secret store, never in the file.
@MainActor @Observable
public final class PairedPhones {
    public static let keychainService = "Bismuth Phone"

    public private(set) var phones: [PairedPhone] = []
    /// Called after a phone is removed, so the control server can drop that phone's connections.
    @ObservationIgnored public var onRemove: ((UUID) -> Void)?
    @ObservationIgnored private var removeObservers: [(UUID) -> Void] = []

    /// Called after a phone is removed, besides `onRemove`; never replaced by an assignment to it.
    public func observeRemoval(_ observer: @escaping (UUID) -> Void) { removeObservers.append(observer) }

    @ObservationIgnored private let file: URL
    @ObservationIgnored private let secrets: any SecretStore

    public init(file: URL, secrets: any SecretStore) {
        self.file = file
        self.secrets = secrets
        guard let data = try? Data(contentsOf: file) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([PairedPhone].self, from: data) {
            phones = decoded
        } else {
            // Keep the unreadable file so the next save cannot silently unpair everyone.
            let aside = file.deletingLastPathComponent().appendingPathComponent(file.lastPathComponent + ".corrupt")
            try? FileManager.default.removeItem(at: aside)
            do {
                try FileManager.default.moveItem(at: file, to: aside)
                BismuthLog.logger(.storage).warning("phones file was unreadable and has been set aside")
            } catch {
                BismuthLog.logger(.storage).error("phones file was unreadable and could not be set aside")
            }
        }
    }

    /// Pairs a phone: makes its id and a 32-byte device key, keeps the key in the secret store and returns it once.
    public func add(_ device: PhoneDeviceInfo) throws -> (PairedPhone, key: String) {
        let phone = PairedPhone(id: UUID(), name: device.name, pairedAt: Date(), topic: device.topic,
                                pushToken: device.pushToken, pushEnvironment: device.pushEnvironment)
        let key = Self.newKey()
        try secrets.set(key, for: phone.id.uuidString)
        do {
            phones.append(phone)
            try save()
        } catch {
            phones.removeAll { $0.id == phone.id }
            try? secrets.remove(phone.id.uuidString)
            throw error
        }
        // One record per push token: a re-paired phone must not leave its old record behind to push twice.
        if let token = phone.pushToken { removeOthers(holding: token, except: phone.id) }
        return (phone, key)
    }

    public func verify(deviceID: UUID, key: String) -> Bool {
        guard phones.contains(where: { $0.id == deviceID }),
              let stored = secrets.value(for: deviceID.uuidString) else { return false }
        return constantTimeEqual(stored, key)
    }

    public func updatePush(deviceID: UUID, token: String?, environment: PushEnvironment?, topic: String) {
        guard phones.contains(where: { $0.id == deviceID }) else { return }
        guard let i = phones.firstIndex(where: { $0.id == deviceID }) else { return }
        phones[i].pushToken = token
        phones[i].pushEnvironment = environment
        phones[i].topic = topic
        do { try save() } catch { BismuthLog.logger(.storage).error("phones file could not be saved") }
        if let token { removeOthers(holding: token, except: deviceID) }
    }

    /// Removes every other record that holds `token` (key revoked, connections closed).
    private func removeOthers(holding token: String, except id: UUID) {
        for other in phones where other.id != id && other.pushToken == token {
            do { try remove(other.id) } catch { BismuthLog.logger(.storage).error("a duplicate phone could not be removed") }
        }
    }

    public func remove(_ id: UUID) throws {
        guard let i = phones.firstIndex(where: { $0.id == id }) else { return }
        let removed = phones.remove(at: i)
        do {
            try save()
        } catch {
            phones.insert(removed, at: i)
            throw error
        }
        // Off the list means the key no longer verifies; a Keychain failure here only leaves a stray item.
        do { try secrets.remove(id.uuidString) } catch {
            BismuthLog.logger(.storage).error("a removed phone's key could not be deleted from the Keychain")
        }
        onRemove?(id)
        for observer in removeObservers { observer(id) }
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(phones).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// 32 random bytes as base64url without padding.
    private static func newKey() -> String {
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

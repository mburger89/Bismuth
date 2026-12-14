@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

@MainActor
@Suite struct PairingTests {
    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("pairing-\(UUID().uuidString)").appendingPathComponent("phones.json")
    }

    private func device(_ name: String = "Max's iPhone") -> PhoneDeviceInfo {
        PhoneDeviceInfo(name: name, topic: "app.bismuth.phone")
    }

    @Test func codeIsEightCharsFromAlphabet() {
        let codes = PairingCodes()
        for _ in 0..<50 {
            let code = codes.newCode()
            #expect(code.count == 8)
            #expect(code.allSatisfy { "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains($0) })
        }
    }

    @Test func codeRedeemsOnce() {
        let codes = PairingCodes()
        let code = codes.newCode()
        #expect(codes.redeem(code))
        #expect(!codes.redeem(code))
    }

    @Test func codeExpiresAfterTenMinutes() {
        let clock = ManualClock()
        let codes = PairingCodes(clock: clock)
        let code = codes.newCode()
        clock.advance(by: .seconds(599))
        #expect(codes.redeem(code))
        let second = codes.newCode()
        clock.advance(by: .seconds(600))
        #expect(!codes.redeem(second))
    }

    @Test func cancelStopsTheLiveCode() {
        let codes = PairingCodes()
        let code = codes.newCode()
        codes.cancel()
        #expect(!codes.redeem(code))
        codes.cancel()
    }

    @Test func fiveWrongAttemptsBurnTheCode() {
        let codes = PairingCodes()
        let code = codes.newCode()
        for _ in 0..<5 { #expect(!codes.redeem("WRONGWRO")) }
        #expect(!codes.redeem(code))
    }

    @Test func fourWrongAttemptsKeepTheCode() {
        let codes = PairingCodes()
        let code = codes.newCode()
        for _ in 0..<4 { #expect(!codes.redeem("WRONGWRO")) }
        #expect(codes.redeem(code))
    }

    @Test func newCodeReplacesOld() {
        let codes = PairingCodes()
        let old = codes.newCode()
        let fresh = codes.newCode()
        #expect(old != fresh)
        #expect(!codes.redeem(old))
        #expect(codes.redeem(fresh))
    }

    @Test func addStoresKeyInSecretsNotFile() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secrets = MemorySecretStore()
        let phones = PairedPhones(file: file, secrets: secrets)
        let (phone, key) = try phones.add(device())
        #expect(key.count == 43)
        #expect(!key.contains("=") && !key.contains("+") && !key.contains("/"))
        #expect(secrets.value(for: phone.id.uuidString) == key)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: Data(key.utf8)) == nil)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func verifyRejectsWrongAndRemoved() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let phones = PairedPhones(file: file, secrets: MemorySecretStore())
        let (phone, key) = try phones.add(device())
        #expect(phones.verify(deviceID: phone.id, key: key))
        #expect(!phones.verify(deviceID: phone.id, key: key + "x"))
        #expect(!phones.verify(deviceID: UUID(), key: key))
        try phones.remove(phone.id)
        #expect(!phones.verify(deviceID: phone.id, key: key))
    }

    @Test func phonesSurviveReload() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secrets = MemorySecretStore()
        let phones = PairedPhones(file: file, secrets: secrets)
        let (phone, key) = try phones.add(device())
        phones.updatePush(deviceID: phone.id, token: "abcd", environment: .production, topic: "app.bismuth.phone")
        let reloaded = PairedPhones(file: file, secrets: secrets)
        #expect(reloaded.phones.count == 1)
        #expect(reloaded.phones[0].id == phone.id)
        #expect(reloaded.phones[0].name == "Max's iPhone")
        #expect(reloaded.phones[0].pushToken == "abcd")
        #expect(reloaded.phones[0].pushEnvironment == .production)
        #expect(reloaded.verify(deviceID: phone.id, key: key))
    }

    @Test func unpairClosesOnlyThatPhone() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let phones = PairedPhones(file: file, secrets: MemorySecretStore())
        let (a, keyA) = try phones.add(device("A"))
        let (b, keyB) = try phones.add(device("B"))
        var removed: [UUID] = []
        phones.onRemove = { removed.append($0) }
        try phones.remove(a.id)
        #expect(removed == [a.id])
        #expect(!phones.verify(deviceID: a.id, key: keyA))
        #expect(phones.verify(deviceID: b.id, key: keyB))
        #expect(phones.phones.map(\.id) == [b.id])
    }

    @Test func failedSaveKeepsPhoneAndKey() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secrets = MemorySecretStore()
        let phones = PairedPhones(file: file, secrets: secrets)
        let (phone, key) = try phones.add(device())
        // A directory where the file belongs makes the atomic save fail.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        var fired = false
        phones.onRemove = { _ in fired = true }
        #expect(throws: (any Error).self) { try phones.remove(phone.id) }
        #expect(!fired)
        #expect(phones.phones.map(\.id) == [phone.id])
        #expect(phones.verify(deviceID: phone.id, key: key))
    }

    @Test func removeDeletesSecretAndToleratesMissingOne() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secrets = MemorySecretStore()
        let phones = PairedPhones(file: file, secrets: secrets)
        let (a, _) = try phones.add(device("A"))
        let (b, _) = try phones.add(device("B"))
        try secrets.remove(b.id.uuidString)
        try phones.remove(a.id)
        try phones.remove(b.id)
        #expect(secrets.accounts.isEmpty)
        #expect(phones.phones.isEmpty)
    }

    @Test func unreadableFileIsSetAsideNotOverwritten() throws {
        let file = tempFile()
        let dir = file.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let junk = Data("not json".utf8)
        try junk.write(to: file)
        let phones = PairedPhones(file: file, secrets: MemorySecretStore())
        #expect(phones.phones.isEmpty)
        let aside = dir.appendingPathComponent("phones.json.corrupt")
        #expect(try Data(contentsOf: aside) == junk)
        _ = try phones.add(device())
        #expect(try Data(contentsOf: aside) == junk)
    }

    @Test func phoneSettingsRoundTrip() throws {
        let settings = PhoneSettings(enabled: true, apnsKeyID: "K1", apnsTeamID: "T1")
        let back = try JSONDecoder().decode(PhoneSettings.self, from: JSONEncoder().encode(settings))
        #expect(back == settings)
    }

    @Test func addRemovesAnOlderRecordWithTheSamePushToken() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let secrets = MemorySecretStore()
        let phones = PairedPhones(file: file, secrets: secrets)
        let (old, oldKey) = try phones.add(PhoneDeviceInfo(name: "Old", topic: "t", pushToken: "tok", pushEnvironment: .development))
        let (other, _) = try phones.add(PhoneDeviceInfo(name: "Other", topic: "t", pushToken: "different", pushEnvironment: .development))
        var removed: [UUID] = []
        phones.onRemove = { removed.append($0) }
        let (fresh, _) = try phones.add(PhoneDeviceInfo(name: "New", topic: "t", pushToken: "tok", pushEnvironment: .development))
        #expect(Set(phones.phones.map(\.id)) == [other.id, fresh.id])
        #expect(removed == [old.id])
        #expect(!phones.verify(deviceID: old.id, key: oldKey))
    }

    @Test func updatePushRemovesAnotherRecordWithTheSameToken() throws {
        let file = tempFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let phones = PairedPhones(file: file, secrets: MemorySecretStore())
        let (a, _) = try phones.add(device("A"))
        let (b, _) = try phones.add(device("B"))
        phones.updatePush(deviceID: a.id, token: "same", environment: .development, topic: "t")
        phones.updatePush(deviceID: b.id, token: "same", environment: .development, topic: "t")
        #expect(phones.phones.map(\.id) == [b.id])
        // Re-registering the same token on the same phone keeps it.
        phones.updatePush(deviceID: b.id, token: "same", environment: .development, topic: "t")
        #expect(phones.phones.map(\.id) == [b.id])
        #expect(PairedPhones(file: file, secrets: MemorySecretStore()).phones.map(\.id) == [b.id])
    }
}

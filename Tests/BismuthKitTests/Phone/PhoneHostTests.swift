@testable import BismuthCore
@testable import BismuthKit
import Foundation
import Testing

/// The phone host: the switch, the listener following the Tailscale addresses, unpairing and the push key. Listeners bind
/// loopback (the test flag) on port 0; secrets and files are in memory or a temp folder.
@MainActor
@Suite struct PhoneHostTests {
    /// What a host under test did: how often it asked for addresses and built listeners, and the listeners it made.
    @MainActor final class Probe {
        var addressReads = 0
        var listenersMade: [TCPListener] = []
        var attached = 0
        var addresses: [String] = []
    }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("phone-host-\(UUID().uuidString)", isDirectory: true)
    }

    private func makeHost(_ f: AppFixture, dir: URL, probe: Probe, secrets: MemorySecretStore = MemorySecretStore(),
                          phones: PairedPhones? = nil, pollEvery: Duration = .milliseconds(20),
                          attach: ((TCPListener) throws -> Void)? = nil,
                          magicDNS: @escaping @Sendable () -> String = { "" }) -> PhoneHost {
        let phones = phones ?? PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets)
        return PhoneHost(
            app: f.app, settingsFile: dir.appendingPathComponent("phone-settings.json"), phones: phones, secrets: secrets,
            addresses: { [probe] in MainActor.assumeIsolated { probe.addressReads += 1; return probe.addresses } },
            pollEvery: pollEvery,
            makeListener: { [probe] _ in
                let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
                MainActor.assumeIsolated { probe.listenersMade.append(listener) }
                return listener
            },
            attach: attach ?? { [probe] listener in
                try listener.start { $0.close() }
                MainActor.assumeIsolated { probe.attached += 1 }
            },
            magicDNS: magicDNS, macName: { "Test Mac" })
    }

    @Test func offMeansNothingListensOrPolls() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            let host = makeHost(f, dir: dir, probe: probe)
            host.start()
            try await Task.sleep(for: .milliseconds(150))
            #expect(host.status == .off)
            #expect(!host.isPolling && !host.isListening)
            #expect(probe.addressReads == 0 && probe.listenersMade.isEmpty)

            // On, then off again: the listener is gone and the polling stops.
            host.setEnabled(true)
            #expect(await waitUntil { host.isListening })
            #expect(host.isPolling)
            host.setEnabled(false)
            #expect(host.status == .off)
            #expect(!host.isPolling && !host.isListening)
            let reads = probe.addressReads
            try await Task.sleep(for: .milliseconds(150))
            #expect(probe.addressReads == reads)
            #expect(probe.listenersMade.count == 1)
        }
    }

    @Test func switchIsSavedAndResumesOnStart() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            let first = makeHost(f, dir: dir, probe: probe)
            first.setEnabled(true)
            first.stop()
            let second = makeHost(f, dir: dir, probe: probe)
            #expect(second.isOn)
            second.start()
            guard case .listening = second.status else { Issue.record("not listening: \(second.status)"); return }
            second.stop()
        }
    }

    @Test func listenerFollowsTailscaleAddressChanges() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            let host = makeHost(f, dir: dir, probe: probe)
            host.setEnabled(true)
            #expect(host.status == .noTailscale)
            #expect(probe.listenersMade.isEmpty)

            probe.addresses = ["100.100.1.2"]
            #expect(await waitUntil { if case .listening = host.status { true } else { false } })
            #expect(probe.listenersMade.count == 1)

            // The same address again changes nothing.
            try await Task.sleep(for: .milliseconds(100))
            #expect(probe.listenersMade.count == 1)

            // A new address rebinds.
            probe.addresses = ["100.100.1.3"]
            #expect(await waitUntil { probe.listenersMade.count == 2 })
            guard case .listening = host.status else { Issue.record("not listening: \(host.status)"); return }
            #expect(probe.listenersMade[0].boundAddresses.isEmpty, "the old listener was stopped")

            // Tailscale goes away: nothing listens.
            probe.addresses = []
            #expect(await waitUntil { host.status == .noTailscale })
            #expect(!host.isListening)
            host.setEnabled(false)
        }
    }

    @Test func aFailedBindShowsTheReasonAndIsRetried() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            var failing = true
            let host = makeHost(f, dir: dir, probe: probe) { listener in
                if failing { throw PhoneHost.AttachError.noControlServer }
                try listener.start { $0.close() }
            }
            host.setEnabled(true)
            #expect(host.status == .failed(PhoneHost.noControlServer))
            #expect(host.isOn, "the switch stays on")
            failing = false
            #expect(await waitUntil { if case .listening = host.status { true } else { false } })
            host.setEnabled(false)
        }
    }

    @Test func unpairInTabClosesConnection() async throws {
        let dir = folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
        let pairing = PairingCodes()
        try await withServer(phones: phones, pairing: pairing) { f, _, path in
            let host = PhoneHost(app: f.app, settingsFile: dir.appendingPathComponent("phone-settings.json"), phones: phones,
                                 pairing: pairing, secrets: MemorySecretStore(), magicDNS: { "" })
            let client = try TestClient(path: path)
            let reply = await client.request(.pair(code: pairing.newCode(),
                                                   device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                                   minVersion: 2, maxVersion: 2))
            guard case .paired? = reply else { Issue.record("not paired"); return }
            let id = try #require(phones.phones.first?.id)
            #expect(!client.isClosed)
            host.unpair(id)
            #expect(phones.phones.isEmpty)
            #expect(await waitUntil { client.isClosed })
        }
    }

    @Test func apnsKeyImportStoresInSecretsOnly() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let secrets = MemorySecretStore()
            let host = makeHost(f, dir: dir, probe: Probe(), secrets: secrets)
            #expect(host.pushText == "Push needs the Key ID, Team ID, key file")

            let pem = "-----BEGIN PRIVATE KEY-----\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBHkwdwIBAQQg\n-----END PRIVATE KEY-----\n"
            let file = dir.appendingPathComponent("AuthKey_ABC123DEFG.p8")
            try pem.write(to: file, atomically: true, encoding: .utf8)
            #expect(host.importAPNsKey(from: file) == nil)
            #expect(secrets.value(for: "apns-key") == pem)
            #expect(host.apnsKeyStored)

            host.setAPNs(keyID: " ABC123DEFG ", teamID: "TEAM123456")
            #expect(host.settings.apnsKeyID == "ABC123DEFG")
            #expect(host.pushText == "Push ready")

            // The identifiers are in the settings file; the key is in no file the host wrote.
            let saved = try String(contentsOf: dir.appendingPathComponent("phone-settings.json"), encoding: .utf8)
            #expect(saved.contains("ABC123DEFG") && saved.contains("TEAM123456"))
            for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) where name != file.lastPathComponent {
                let text = (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? ""
                #expect(!text.contains("MIGTAgEAMBMG"), "\(name)")
            }

            // A file that is not a key is refused and leaves the stored key alone.
            let junk = dir.appendingPathComponent("junk.p8")
            try "hello".write(to: junk, atomically: true, encoding: .utf8)
            #expect(host.importAPNsKey(from: junk) != nil)
            #expect(host.apnsImportError != nil)
            #expect(secrets.value(for: "apns-key") == pem)
        }
    }

    @Test func inviteCarriesAddressesPortAndAFreshCode() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2", "fd7a:115c:a1e0::1"]
            let host = makeHost(f, dir: dir, probe: probe)
            let first = host.newInvite()
            let second = host.newInvite()
            #expect(first.code != second.code)
            #expect(second.addresses == probe.addresses && second.port == 11536 && second.macName == "Test Mac")
            #expect(second.host == "")
            #expect(host.invite == second)
            let expires = try #require(host.inviteExpires)
            #expect(abs(expires.timeIntervalSinceNow - 600) < 5)
            #expect(PairingInvite(link: second.link()) == second)
            // Only the second code works.
            #expect(!host.pairing.redeem(first.code))
            #expect(host.pairing.redeem(second.code))
        }
    }

    @Test func magicDNSNameComesFromTailscaleStatus() {
        let json = Data(#"{"Self":{"DNSName":"max-mac.tail1234.ts.net.","HostName":"x"},"Peer":{}}"#.utf8)
        #expect(PhoneHost.dnsName(fromStatus: json) == "max-mac.tail1234.ts.net")
        #expect(PhoneHost.dnsName(fromStatus: Data("not json".utf8)) == "")
        #expect(PhoneHost.dnsName(fromStatus: Data(#"{"Self":{}}"#.utf8)) == "")
    }

    @Test func turningOffTellsTheWindowOwner() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            let host = makeHost(f, dir: dir, probe: probe)
            var calls = 0
            host.onDisabled = { calls += 1 }
            host.setEnabled(true)
            #expect(calls == 0)
            host.setEnabled(false)
            #expect(calls == 1)
        }
    }

    @Test func appModelKnowsWhenPhoneIsOn() async throws {
        try await withFixture { f in
            #expect(!f.app.isPhoneOn)
            let probe = Probe()
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            f.app.phoneHost = makeHost(f, dir: dir, probe: probe)
            f.app.phoneHost.setEnabled(true)
            #expect(f.app.isPhoneOn)
            f.app.phoneHost.setEnabled(false)
        }
    }

    @Test func aCodeStopsWorkingOnDoneAndWhenTheSwitchGoesOff() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            let host = makeHost(f, dir: dir, probe: probe)
            host.setEnabled(true)
            #expect(await waitUntil { host.isListening })
            let done = host.newInvite().code
            host.endPairing()
            #expect(host.invite == nil && host.inviteBitmap == nil)
            #expect(!host.pairing.redeem(done))

            let off = host.newInvite().code
            #expect(host.inviteBitmap != nil)
            host.setEnabled(false)
            #expect(host.invite == nil)
            #expect(!host.pairing.redeem(off))
        }
    }

    @Test func openingThePairingViewMintsANewCodeEachTime() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            let host = makeHost(f, dir: dir, probe: probe)
            host.pairingOpened()
            #expect(host.invite == nil)  // off: nothing to pair with
            host.setEnabled(true)
            #expect(await waitUntil { host.isListening })
            host.pairingOpened()
            let first = try #require(host.invite).code
            host.pairingOpened()
            let second = try #require(host.invite).code
            #expect(first != second)
            #expect(!host.pairing.redeem(first))
            #expect(host.pairing.redeem(second))
            host.setEnabled(false)
        }
    }

    @Test func aNameLookupStartedBeforeStopIsIgnored() async throws {
        try await withFixture { f in
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let probe = Probe()
            probe.addresses = ["100.100.1.2"]
            let gate = DispatchSemaphore(value: 0)
            let host = makeHost(f, dir: dir, probe: probe, magicDNS: { gate.wait(); return "late.example.ts.net" })
            host.setEnabled(true)
            #expect(await waitUntil { host.isListening })
            host.setEnabled(false)
            gate.signal()
            try await Task.sleep(for: .milliseconds(150))
            host.setEnabled(true)
            #expect(await waitUntil { host.isListening })
            #expect(host.newInvite().host == "")
            gate.signal()
            host.setEnabled(false)
        }
    }
}

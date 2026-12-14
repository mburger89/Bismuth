@testable import BismuthCore
@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

extension ProcessSuites {
    /// The Phone tab. The host under test binds loopback on port 0 and attaches to nothing.
    @MainActor
    @Suite(.serialized) struct PhoneSettingsViewTests {
        private func window(_ f: AppFixture) throws -> TestWindow {
            let window = try TestWindow(size: Size(width: Pixels(700), height: Pixels(1800))) {
                settingsWindowElement(SettingsWindowRoot(app: f.app, close: {}, gone: {}))
            }
            window.tick()
            window.tick()
            return window
        }

        private func has(_ w: TestWindow, _ id: String) -> Bool { (try? w.element(identifier: id)) != nil }

        private func installHost(_ f: AppFixture, addresses: [String]) -> PhoneHost {
            let dir = f.root.appendingPathComponent("phone-view", isDirectory: true)
            let secrets = MemorySecretStore()
            let host = PhoneHost(
                app: f.app, settingsFile: dir.appendingPathComponent("phone-settings.json"),
                phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: secrets), secrets: secrets,
                addresses: { addresses }, pollEvery: .seconds(60),
                makeListener: { _ in TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true) },
                attach: { try $0.start { $0.close() } }, magicDNS: { "" }, macName: { "Test Mac" })
            f.app.phoneHost = host
            return host
        }

        private func openPhoneTab(_ f: AppFixture) async throws -> TestWindow {
            let w = try window(f)
            try await w.runUntil { has(w, "settings.tab.phone") }
            try w.click(w.element(identifier: "settings.tab.phone"))
            try await w.runUntil { has(w, "phone.enabled") }
            return w
        }

        @Test func offShowsOnlyTheSwitchAndAnExplanation() async throws {
            try await withFixture { f in
                let host = installHost(f, addresses: ["100.100.1.2"])
                let w = try await openPhoneTab(f)
                #expect(has(w, "phone.explanation"))
                for id in ["phone.status", "phone.pair", "phone.apns.choose", "phone.apns.keyID"] { #expect(!has(w, id), "\(id)") }
                #expect(host.status == .off && !host.isListening && !host.isPolling)
            }
        }

        @Test func switchOnShowsStatusPairingPhonesAndPushRows() async throws {
            try await withFixture { f in
                let host = installHost(f, addresses: ["100.100.1.2"])
                let phone = try host.phones.add(PhoneDeviceInfo(name: "Max's iPhone", topic: "app.bismuth.phone")).0
                let w = try await openPhoneTab(f)
                try w.click(w.element(identifier: "phone.enabled"))
                try await w.runUntil { has(w, "phone.status") }
                #expect(host.isOn && host.isListening)
                let status = try w.element(identifier: "phone.status")
                #expect((status.value ?? status.label ?? "").hasPrefix("Listening on "))
                #expect(!has(w, "phone.explanation"))
                for id in ["phone.pair", "phone.apns.choose", "phone.apns.keyID", "phone.apns.teamID", "phone.apns.status",
                           "phone.row.\(phone.id.uuidString)", "phone.unpair.\(phone.id.uuidString)"] {
                    #expect(has(w, id), "\(id)")
                }
                #expect(!has(w, "phone.qr"))

                // Pair a phone: a QR, the expiry and the copy button; a new code each time it is opened.
                try w.click(w.element(identifier: "phone.pair"))
                try await w.runUntil { has(w, "phone.qr") }
                #expect(has(w, "phone.expiry") && has(w, "phone.copyLink"))
                let first = try #require(host.invite)
                try w.click(w.element(identifier: "phone.newCode"))
                #expect(try #require(host.invite).code != first.code)
                try w.click(w.element(identifier: "phone.pairDone"))
                try await w.runUntil { !has(w, "phone.qr") }
                try w.click(w.element(identifier: "phone.pair"))
                try await w.runUntil { has(w, "phone.qr") }
                #expect(try #require(host.invite).code != first.code)

                // Leaving the tab and coming back shows a new code, and the old one no longer works.
                let before = try #require(host.invite).code
                try w.click(w.element(identifier: "settings.tab.serve"))
                try await w.runUntil { !has(w, "phone.enabled") }
                #expect(host.invite == nil)
                #expect(!host.pairing.redeem(before))
                try w.click(w.element(identifier: "settings.tab.phone"))
                try await w.runUntil { has(w, "phone.qr") }
                #expect(try #require(host.invite).code != before)

                // Done also cancels the code.
                let shown = try #require(host.invite).code
                try w.click(w.element(identifier: "phone.pairDone"))
                try await w.runUntil { !has(w, "phone.qr") }
                #expect(!host.pairing.redeem(shown))

                // Unpair removes the row.
                try w.click(w.element(identifier: "phone.unpair.\(phone.id.uuidString)"))
                try await w.runUntil { !has(w, "phone.row.\(phone.id.uuidString)") }
                #expect(host.phones.phones.isEmpty)
                #expect(has(w, "phone.none"))

                // Off again: back to the switch alone, nothing listening.
                try w.click(w.element(identifier: "phone.enabled"))
                try await w.runUntil { has(w, "phone.explanation") }
                #expect(!host.isListening && !host.isPolling)
            }
        }

        @Test func noTailscaleAndFailureCopy() {
            typealias V = PhoneSettingsView
            #expect(V.statusText(.noTailscale) == "Tailscale isn\u{2019}t running on this Mac")
            #expect(V.statusText(.listening(["100.1.1.1", "fd7a::1"])) == "Listening on 100.1.1.1, fd7a::1")
            #expect(V.statusText(.failed("Boom")) == "Boom")
            #expect(V.statusText(.off) == "Off")
        }

        @Test func tabSitsAfterServe() async throws {
            try await withFixture { f in
                _ = installHost(f, addresses: [])
                let w = try window(f)
                try await w.runUntil { has(w, "settings.tab.phone") }
                let serve = try w.element(identifier: "settings.tab.serve")
                let phone = try w.element(identifier: "settings.tab.phone")
                let appearance = try w.element(identifier: "settings.tab.appearance")
                #expect(serve.frame.minX.value < phone.frame.minX.value && phone.frame.minX.value < appearance.frame.minX.value)
            }
        }
    }
}

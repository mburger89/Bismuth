import BismuthCore
import Foundation
import MetalUI
import Observation

/// What the phone listener is doing, for the Phone tab's status line.
enum PhoneStatus: Equatable {
    case off
    /// The switch is on but the Mac has no Tailscale address (Tailscale isn't running); nothing listens until one appears.
    case noTailscale
    case listening([String])
    case failed(String)
}

/// Owns phone access: the switch (kept in `phone-settings.json`), the TCP listener on the Mac's Tailscale addresses, the
/// pairing codes and the paired phones. With the switch off nothing listens, nothing polls and nothing is observed.
@MainActor @Observable
final class PhoneHost {
    static let port: UInt16 = 11536
    static let apnsKeyAccount = "apns-key"
    static let noControlServer = "Another Bismuth on this Mac is already handling phones."

    /// The listener for the given Tailscale addresses on the phone port. Tests map them to loopback.
    typealias ListenerFactory = ([String]) throws -> TCPListener

    private(set) var status = PhoneStatus.off
    private(set) var settings: PhoneSettings
    /// Set when `phone-settings.json` could not be written; the tab shows it.
    private(set) var saveError: String?
    /// The pairing the tab is showing: its invite and when its code stops working. Nil until "Pair a phone" is pressed.
    private(set) var invite: PairingInvite?
    private(set) var inviteExpires: Date?
    /// The QR for `invite`, made once when the invite is made.
    private(set) var inviteBitmap: ImageBitmap?
    /// Whether an APNs key is stored (the tab never reads the key itself). Looked up on first use, not at launch.
    var apnsKeyStored: Bool {
        _ = keyRevision
        if let apnsKeyKnown { return apnsKeyKnown }
        let stored = secrets.contains(Self.apnsKeyAccount)
        apnsKeyKnown = stored
        return stored
    }
    private var keyRevision = 0
    @ObservationIgnored private var apnsKeyKnown: Bool?
    /// Why the last key import failed.
    private(set) var apnsImportError: String?

    let phones: PairedPhones
    let pairing: PairingCodes
    /// Sends push notifications to the paired phones.
    @ObservationIgnored private(set) lazy var push = PushSender(
        phones: phones, settings: { [weak self] in self?.settings ?? PhoneSettings() }, secrets: secrets,
        transport: pushTransport, idleSeconds: idleSeconds)
    @ObservationIgnored private let pushTransport: any PushTransport
    @ObservationIgnored private let idleSeconds: () -> TimeInterval

    @ObservationIgnored private weak var app: AppModel?
    @ObservationIgnored private let settingsFile: URL
    @ObservationIgnored private let secrets: any SecretStore
    @ObservationIgnored private let addresses: () -> [String]
    @ObservationIgnored private let pollEvery: Duration
    @ObservationIgnored private let makeListener: ListenerFactory
    @ObservationIgnored private let attach: (TCPListener) throws -> Void
    @ObservationIgnored private let magicDNS: @Sendable () -> String
    @ObservationIgnored private let macName: () -> String
    @ObservationIgnored private var listener: TCPListener?
    @ObservationIgnored private var listeningOn: [String] = []
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    /// The Mac's MagicDNS name, read off the main actor when the listener (re)binds; empty until known.
    @ObservationIgnored private var dnsName = ""
    @ObservationIgnored private var dnsLookup: Task<Void, Never>?
    /// Runs when the switch is turned off (the window may need to come back).
    @ObservationIgnored var onDisabled: (@MainActor () -> Void)?

    init(app: AppModel, settingsFile: URL, phones: PairedPhones, pairing: PairingCodes = PairingCodes(),
         secrets: any SecretStore, addresses: @escaping () -> [String] = TailscaleAddresses.current,
         pollEvery: Duration = .seconds(15), makeListener: ListenerFactory? = nil,
         attach: ((TCPListener) throws -> Void)? = nil,
         magicDNS: @escaping @Sendable () -> String = PhoneHost.readMagicDNSName,
         macName: @escaping () -> String = { Host.current().localizedName ?? ProcessInfo.processInfo.hostName },
         pushTransport: any PushTransport = URLSessionPushTransport(),
         idleSeconds: @escaping () -> TimeInterval = PushSender.macIdleSeconds) {
        self.app = app
        self.settingsFile = settingsFile
        self.phones = phones
        self.pairing = pairing
        self.secrets = secrets
        self.addresses = addresses
        self.pollEvery = pollEvery
        self.makeListener = makeListener ?? { TCPListener(addresses: $0, port: PhoneHost.port) }
        self.attach = attach ?? { [weak app] listener in
            guard let app else { throw AttachError.noControlServer }
            try app.attachPhoneListener(listener)
        }
        self.magicDNS = magicDNS
        self.macName = macName
        self.pushTransport = pushTransport
        self.idleSeconds = idleSeconds
        settings = Self.load(settingsFile)
    }

    enum AttachError: Error { case noControlServer }

    /// Whether the switch is on (closing the window keeps the app while it is).
    var isOn: Bool { settings.enabled }

    // MARK: Switch

    /// Starts listening when the saved switch is on (launch). Does nothing when it is off.
    func start() {
        guard settings.enabled else { return }
        begin()
    }

    /// Stops listening and polling without changing the saved switch (quit).
    func stop() {
        pollTask?.cancel()
        pollTask = nil
        dnsLookup?.cancel()
        dnsLookup = nil
        dropListener()
        status = .off
    }

    func setEnabled(_ on: Bool) {
        guard on != settings.enabled else { return }
        settings.enabled = on
        save()
        if on {
            begin()
        } else {
            stop()
            endPairing()
            onDisabled?()
        }
    }

    private func begin() {
        reconcile()
        guard pollTask == nil else { return }
        let interval = pollEvery
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.reconcile()
            }
        }
    }

    /// Makes the listener match the Mac's Tailscale addresses now: none stops it, new ones rebind it, a failed bind is retried.
    func reconcile() {
        guard settings.enabled else { return }
        let current = addresses()
        if current.isEmpty {
            dropListener()
            setStatus(.noTailscale)
            return
        }
        if listener != nil, current == listeningOn { return }
        dropListener()
        do {
            let fresh = try makeListener(current)
            do { try attach(fresh) } catch { fresh.stop(); throw error }
            listener = fresh
            listeningOn = current
            setStatus(.listening(fresh.boundAddresses))
            lookUpName()
        } catch {
            setStatus(.failed(Self.failureText(error)))
        }
    }

    /// Assigns only a changed status, so an open Phone tab does not redraw on every poll.
    private func setStatus(_ next: PhoneStatus) {
        if status != next { status = next }
    }

    private func dropListener() {
        listener?.stop()
        listener = nil
        listeningOn = []
    }

    static func failureText(_ error: Error) -> String {
        if let error = error as? TCPListener.StartError, case .system(let address, let code) = error {
            return "Couldn\u{2019}t listen on \(address): \(String(cString: strerror(code)))."
        }
        if error is AttachError { return noControlServer }
        return "Couldn\u{2019}t listen for the phone."
    }

    /// Whether a listener is bound (tests).
    var isListening: Bool { listener != nil }
    /// Whether the address poll is running (tests).
    var isPolling: Bool { pollTask != nil }

    // MARK: Pairing

    /// A new one-time code and the invite that carries it. The previous code stops working.
    @discardableResult
    func newInvite() -> PairingInvite {
        let code = pairing.newCode()
        if dnsName.isEmpty { lookUpName() }
        let made = PairingInvite(host: dnsName, addresses: addresses(), port: Self.port, macName: macName(), code: code,
                                 minVersion: RemoteProtocol.phoneVersions.lowerBound,
                                 maxVersion: RemoteProtocol.phoneVersions.upperBound)
        invite = made
        inviteBitmap = QRCode.bitmap(for: made.link())
        inviteExpires = Date().addingTimeInterval(TimeInterval(PairingCodes.lifetime.components.seconds))
        return made
    }

    /// Hides the pairing code and stops it working (the tab's "Done", the tab or Settings closing, the switch going off).
    func endPairing() {
        pairing.cancel()
        invite = nil
        inviteExpires = nil
        inviteBitmap = nil
    }

    /// The pairing view opened: always a new code, never an earlier one. Only while listening, since an invite needs addresses.
    func pairingOpened() {
        guard isOn, case .listening = status else { return }
        newInvite()
    }

    func unpair(_ id: UUID) {
        do {
            try phones.remove(id)
            saveError = nil
        } catch {
            saveError = "Couldn\u{2019}t unpair that phone: \(error.localizedDescription)"
        }
    }

    // MARK: Push key

    /// Keeps the key of a `.p8` file in the secret store; the file itself is not kept. Nil on success, else a message.
    @discardableResult
    func importAPNsKey(from file: URL) -> String? {
        let failure: String? = {
            guard let data = try? Data(contentsOf: file), data.count <= 16 << 10,
                  let text = String(data: data, encoding: .utf8), text.contains("PRIVATE KEY") else {
                return "That doesn\u{2019}t look like an APNs key (.p8) file."
            }
            do {
                try secrets.set(text, for: Self.apnsKeyAccount)
                return nil
            } catch {
                return "Couldn\u{2019}t store the key in the Keychain."
            }
        }()
        apnsImportError = failure
        apnsKeyKnown = secrets.contains(Self.apnsKeyAccount)
        keyRevision += 1
        return failure
    }

    func setAPNs(keyID: String?, teamID: String?) {
        func clean(_ text: String?) -> String? {
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        let next = (clean(keyID), clean(teamID))
        guard next != (settings.apnsKeyID, settings.apnsTeamID) else { return }
        settings.apnsKeyID = next.0
        settings.apnsTeamID = next.1
        save()
    }

    /// What push still needs, empty when it is ready.
    var pushMissing: [String] {
        var missing: [String] = []
        if settings.apnsKeyID == nil { missing.append("Key ID") }
        if settings.apnsTeamID == nil { missing.append("Team ID") }
        if !apnsKeyStored { missing.append("key file") }
        return missing
    }

    var pushText: String {
        let missing = pushMissing
        return missing.isEmpty ? "Push ready" : "Push needs the " + missing.joined(separator: ", ")
    }

    // MARK: Settings file

    private static func load(_ file: URL) -> PhoneSettings {
        guard let data = try? Data(contentsOf: file), let decoded = try? JSONDecoder().decode(PhoneSettings.self, from: data) else {
            return PhoneSettings()
        }
        return decoded
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: settingsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(settings).write(to: settingsFile, options: .atomic)
            saveError = nil
        } catch {
            saveError = "Couldn\u{2019}t save the phone settings: \(error.localizedDescription)"
        }
    }

    // MARK: MagicDNS

    private func lookUpName() {
        guard dnsLookup == nil else { return }
        let read = magicDNS
        dnsLookup = Task { [weak self] in
            let name = await Task.detached(priority: .utility) { read() }.value
            // A stop (or a newer lookup) cancelled this one: its answer is dropped.
            guard let self, !Task.isCancelled else { return }
            dnsName = name
            dnsLookup = nil
        }
    }

    /// The Mac's MagicDNS name from `tailscale status --json` (`Self.DNSName`, trailing dot dropped). "" when the CLI is
    /// missing, slow (over about 2 s) or answers something unexpected.
    nonisolated static func readMagicDNSName() -> String {
        let candidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale",
                          "/usr/local/bin/tailscale"]
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return "" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["status", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return "" }
        // The output is read while the process runs so a large answer cannot fill the pipe and stall it.
        let reader = DispatchGroup()
        nonisolated(unsafe) var output = Data()
        reader.enter()
        DispatchQueue.global(qos: .utility).async {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }
        if done.wait(timeout: .now() + 2) == .timedOut { process.terminate(); _ = done.wait(timeout: .now() + 1) }
        // Output the reader may still be writing is not read.
        guard reader.wait(timeout: .now() + 1) == .success else { return "" }
        return dnsName(fromStatus: output)
    }

    nonisolated static func dnsName(fromStatus data: Data) -> String {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let me = root["Self"] as? [String: Any], var name = me["DNSName"] as? String else { return "" }
        while name.hasSuffix(".") { name.removeLast() }
        return name
    }
}

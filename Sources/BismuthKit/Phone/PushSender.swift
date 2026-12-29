import BismuthCore
import CoreGraphics
import Foundation

/// Sends one request to APNs and returns the status and body. A protocol so tests send nothing over the network.
protocol PushTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Int, Data)
}

struct URLSessionPushTransport: PushTransport {
    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, data)
    }
}

/// Pushes straight to Apple's push service for every paired phone that has a device token. Sends happen in URLSession (off
/// the main actor); failures are logged, never shown.
@MainActor
final class PushSender {
    static let productionHost = "https://api.push.apple.com"
    static let developmentHost = "https://api.sandbox.push.apple.com"

    private let phones: PairedPhones
    private let settings: () -> PhoneSettings
    private let secrets: any SecretStore
    private let transport: any PushTransport
    private let idleSeconds: () -> TimeInterval
    private var token: (inputs: [String], signer: APNsToken)?

    init(phones: PairedPhones, settings: @escaping () -> PhoneSettings, secrets: any SecretStore,
         transport: any PushTransport = URLSessionPushTransport(),
         idleSeconds: @escaping () -> TimeInterval = PushSender.macIdleSeconds) {
        self.phones = phones
        self.settings = settings
        self.secrets = secrets
        self.transport = transport
        self.idleSeconds = idleSeconds
    }

    /// Seconds since the last keyboard, mouse or other input on the Mac.
    nonisolated static func macIdleSeconds() -> TimeInterval {
        // All ones is CoreGraphics' "any input event".
        guard let anyInput = CGEventType(rawValue: ~0) else { preconditionFailure("CGEventType takes any raw value") }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
    }

    /// Decides by the rules and, when it is a go, sends to every phone with a token. Nothing is sent without the key, Key ID
    /// and Team ID.
    func notify(_ kind: PushKind, startedFromPhone: Bool, foregroundPhones: [UUID: UUID?]) async {
        guard settings().enabled else { return }
        guard PushRules.shouldSend(kind, startedFromPhone: startedFromPhone, macIdleSeconds: idleSeconds(),
                                   foregroundPhones: foregroundPhones) else { return }
        let targets = phones.phones.filter { $0.pushToken?.isEmpty == false }
        guard !targets.isEmpty, var signer = signer() else { return }
        let bearer = signer.bearer()
        guard !bearer.isEmpty else { return }
        token?.signer = signer
        let body = Self.payload(for: kind)
        for phone in targets {
            guard let deviceToken = phone.pushToken,
                  let request = Self.request(token: deviceToken, environment: phone.pushEnvironment ?? .production,
                                             topic: phone.topic, bearer: bearer, body: body) else { continue }
            do {
                let (status, data) = try await transport.send(request)
                if status == 410 || (status == 400 && Self.reason(data) == "BadDeviceToken") {
                    // Only if the phone has not registered a new token meanwhile.
                    if let now = phones.phones.first(where: { $0.id == phone.id }), now.pushToken == deviceToken {
                        phones.updatePush(deviceID: phone.id, token: nil, environment: now.pushEnvironment, topic: now.topic)
                    }
                } else if status != 200 {
                    BismuthLog.logger(.chat).error("a push was refused with status \(status)")
                }
            } catch {
                BismuthLog.logger(.chat).error("a push could not be sent")
            }
        }
    }

    private func signer() -> APNsToken? {
        let current = settings()
        guard let keyID = current.apnsKeyID, let teamID = current.apnsTeamID,
              let pem = secrets.value(for: PhoneHost.apnsKeyAccount) else { return nil }
        let inputs = [pem, keyID, teamID]
        if let token, token.inputs == inputs { return token.signer }
        guard let made = try? APNsToken(keyPEM: pem, keyID: keyID, teamID: teamID) else {
            BismuthLog.logger(.chat).error("the APNs key could not be read")
            return nil
        }
        token = (inputs, made)
        return made
    }

    static func request(token: String, environment: PushEnvironment, topic: String, bearer: String, body: Data) -> URLRequest? {
        let host = environment == .development ? developmentHost : productionHost
        guard let url = URL(string: "\(host)/3/device/\(token)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("bearer \(bearer)", forHTTPHeaderField: "authorization")
        request.setValue(topic, forHTTPHeaderField: "apns-topic")
        request.setValue("alert", forHTTPHeaderField: "apns-push-type")
        request.setValue("10", forHTTPHeaderField: "apns-priority")
        request.httpBody = body
        return request
    }

    /// Only the fixed text, the chat ID and, for an approval, its block ID. Nothing from the chat.
    static func payload(for kind: PushKind) -> Data {
        var aps: [String: Any] = ["alert": kind.text]
        var root: [String: Any] = ["chat": kind.chatID.uuidString]
        if case .approval(_, let blockID) = kind {
            aps["category"] = "APPROVAL"
            root["block"] = blockID
        }
        root["aps"] = aps
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data()
    }

    private static func reason(_ data: Data) -> String? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["reason"] as? String
    }
}

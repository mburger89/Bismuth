import BismuthCore
import Foundation

/// The one-time code shown as a QR for pairing a phone. One code is live at a time: it works once, for ten minutes, and
/// is burned after five wrong guesses.
@MainActor
public final class PairingCodes {
    public nonisolated static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
    public nonisolated static let length = 8
    public static let lifetime = Duration.seconds(600)
    public static let maxWrongAttempts = 5

    private struct Live {
        let code: String
        let isExpired: () -> Bool
        var wrongAttempts = 0
    }

    private let clock: any Clock<Duration>
    private let random: () -> String
    private var live: Live?

    public init(clock: any Clock<Duration> = ContinuousClock(), random: @escaping () -> String = PairingCodes.newCode) {
        self.clock = clock
        self.random = random
    }

    /// A fresh random code from the pairing alphabet.
    public nonisolated static func newCode() -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<length).map { _ in
            guard let letter = alphabet.randomElement(using: &generator) else { preconditionFailure("the alphabet is never empty") }
            return letter
        })
    }

    private static func expiry(_ clock: some Clock<Duration>) -> () -> Bool {
        let deadline = clock.now.advanced(by: lifetime)
        return { clock.now >= deadline }
    }

    /// Makes and returns a new code, replacing any earlier one.
    public func newCode() -> String {
        let code = random()
        let clock = self.clock
        live = Live(code: code, isExpired: Self.expiry(clock))
        return code
    }

    /// Drops the live code, so it can no longer be redeemed (the pairing view closed or the switch went off).
    public func cancel() { live = nil }

    /// True once for the live code. A wrong guess counts against the live code; the fifth burns it.
    public func redeem(_ code: String) -> Bool {
        guard var current = live else { return false }
        if current.isExpired() { live = nil; return false }
        if constantTimeEqual(code, current.code) {
            live = nil
            return true
        }
        current.wrongAttempts += 1
        live = current.wrongAttempts >= Self.maxWrongAttempts ? nil : current
        return false
    }
}

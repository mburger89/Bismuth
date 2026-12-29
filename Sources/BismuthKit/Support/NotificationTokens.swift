import Foundation

/// Block observers on a notification center, removed when this goes. Delivered on the main queue.
final class NotificationTokens {
    private let center: NotificationCenter
    private var tokens: [any NSObjectProtocol] = []

    init(center: NotificationCenter = .default) { self.center = center }

    func observe(_ name: Notification.Name, using block: @escaping @Sendable (Notification) -> Void) {
        tokens.append(center.addObserver(forName: name, object: nil, queue: .main, using: block))
    }

    deinit {
        for token in tokens { center.removeObserver(token) }
    }
}

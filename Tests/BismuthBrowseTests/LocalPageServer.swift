import Foundation
import Network

/// A tiny HTTP server on 127.0.0.1 and a random port, for tests. It serves the files in `Pages/`, plus
/// `/redirect?to=<url>` (a 302) and `/never-quiet` (a page that adds a DOM node every 100 ms forever).
final class LocalPageServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "LocalPageServer")
    private let pagesDirectory: URL
    private(set) var port: UInt16 = 0

    /// Starts listening and waits until the port is known.
    init() async throws {
        pagesDirectory = Bundle.module.resourceURL!.appendingPathComponent("Pages")
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        port = try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.first() { continuation.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if once.first() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var fired = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if fired { return false }; fired = true; return true }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data, let request = String(data: data, encoding: .utf8) else { connection.cancel(); return }
            let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let (head, body) = self.response(for: target)
            var payload = Data(head.utf8)
            payload.append(body)
            connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func response(for target: String) -> (String, Data) {
        let components = URLComponents(string: "http://x" + target)
        let path = components?.path ?? "/"
        if path == "/redirect", let to = components?.queryItems?.first(where: { $0.name == "to" })?.value {
            return ("HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", Data())
        }
        if path == "/never-quiet" {
            let html = """
            <!doctype html><html><head><title>Never Quiet</title></head><body><script>
            setInterval(function () { document.body.appendChild(document.createElement('p')).textContent = 'tick'; }, 100);
            </script></body></html>
            """
            return ok(Data(html.utf8))
        }
        let file = pagesDirectory.appendingPathComponent(String(path.dropFirst()))
        if !path.contains(".."), let data = try? Data(contentsOf: file) { return ok(data) }
        return ("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", Data())
    }

    private func ok(_ body: Data) -> (String, Data) {
        ("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n", body)
    }
}

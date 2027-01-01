@testable import BismuthCore
@testable import BismuthKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// A real JPEG of the given size.
private func jpegData(width: Int, height: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

@MainActor
private func withPhoneServer(script: [String: Any] = ["tokens": ["Hello", " world"], "delayMs": 1],
                             _ body: (AppFixture, ControlServer, URL, PairingCodes, PairedPhones) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("phone-upload-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let phones = PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore())
    let pairing = PairingCodes()
    try await withServer(script: script, phones: phones, pairing: pairing) { f, server, path in
        try await body(f, server, path, pairing, phones)
    }
}

@MainActor
private func pairedPhone(_ path: URL, _ pairing: PairingCodes) async throws -> TestClient {
    let client = try TestClient(path: path)
    let reply = await client.request(.pair(code: pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                           minVersion: 2, maxVersion: 2))
    guard case .paired? = reply else { throw PairingFailed() }
    return client
}

private struct PairingFailed: Error {}

/// The phone's own new chat.
@MainActor
private func newChat(_ f: AppFixture, _ phone: TestClient) async throws -> ChatSession {
    _ = await phone.request(.newChat)
    guard case .snapshot(let snapshot)? = await phone.request(.attach(lastBlocks: 50)) else { throw PairingFailed() }
    return try #require(f.app.sessionFor(snapshot.chatID))
}

/// Files under `Attachments/<chatID>/`.
@MainActor
private func storedFiles(_ f: AppFixture, _ session: ChatSession) -> [String] {
    let folder = f.app.attachmentStore.root.appendingPathComponent(session.id.uuidString)
    return (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
}

@MainActor
@Suite struct PhoneUploadTests {
    @Test func jpegUploadAttachesToPhonesChat() async throws {
        try await withPhoneServer { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            let jpeg = jpegData(width: 64, height: 48)
            #expect(await phone.request(.sendImages(text: "what is this?", images: [ImageUpload(data: jpeg, typeHint: "image/jpeg")])) == .ok)
            let blocks = session.log.blocks
            guard case .user(_, let text, let images)? = blocks.first(where: { if case .user = $0 { true } else { false } }) else {
                Issue.record("no user block"); return
            }
            #expect(text == "what is this?")
            let image = try #require(images.first)
            #expect(images.count == 1)
            let file = f.app.attachmentStore.url(chatID: session.id, file: image.file)
            #expect(file.deletingLastPathComponent().lastPathComponent == session.id.uuidString)
            #expect(FileManager.default.fileExists(atPath: file.path))
            // The same recognised-text step a path send runs: what the recognizer reads from the stored file.
            let expected = await TextRecognizer.recognize(file)
            #expect((image.recognizedText ?? "") == expected)
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func imageOnlyMessageIsSent() async throws {
        try await withPhoneServer { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            #expect(await phone.request(.sendImages(text: "", images: [ImageUpload(data: jpegData(width: 32, height: 32))])) == .ok)
            #expect(storedFiles(f, session).count >= 1)
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func badUploadsRefusedAndLeaveNoFiles() async throws {
        try await withPhoneServer { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            let good = ImageUpload(data: jpegData(width: 32, height: 32), typeHint: "image/jpeg")

            // Corrupt bytes after a good image: the good one is removed again.
            let corrupt = ImageUpload(data: Data("not an image".utf8), typeHint: "image/jpeg")
            #expect(await phone.request(.sendImages(text: "x", images: [good, corrupt])) == .refused(ImageIntakeError.unreadable.userMessage))
            #expect(await waitUntil { storedFiles(f, session).isEmpty })

            // Nine images: refused before any is stored.
            let nine = Array(repeating: good, count: 9)
            #expect(await phone.request(.sendImages(text: "x", images: nine)) == .refused(ImageIntakeError.tooMany.userMessage))
            #expect(storedFiles(f, session).isEmpty)

            // The chat took nothing.
            #expect(!session.log.blocks.contains { if case .user = $0 { true } else { false } })
        }
    }

    @Test func aVideoFromThePhoneIsRefusedLikeAnUnsupportedFile() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-pv-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: file) }
        try await LiveVideoTests.writeClip([(220, 30, 30)], seconds: 1, width: 64, height: 36, to: file)
        let video = ImageUpload(data: try Data(contentsOf: file), typeHint: "video/mp4")
        try await withPhoneServer { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            #expect(await phone.request(.sendImages(text: "x", images: [video])) == .refused(ImageIntakeError.unreadable.userMessage))
            #expect(storedFiles(f, session).isEmpty)
            #expect(!session.log.blocks.contains { if case .user = $0 { true } else { false } })
        }
    }

    @Test func replyStartingDuringIntakeLeavesNoFiles() async throws {
        try await withPhoneServer(script: ["tokens": (0..<200).map { $0 % 2 == 0 ? "x" : "y" }, "delayMs": 30]) { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            let images = Array(repeating: ImageUpload(data: jpegData(width: 64, height: 64), typeHint: "image/jpeg"), count: 8)
            async let reply = phone.request(.sendImages(text: "x", images: images))
            // The first photo is stored while the rest are still being taken in; a reply starts then.
            #expect(await waitUntil { !storedFiles(f, session).isEmpty })
            session.send("from the Mac")
            #expect(session.isGenerating)
            #expect(await reply == .refused(ControlServer.stillRunning))
            #expect(await waitUntil { storedFiles(f, session).isEmpty })
            session.stop()
            #expect(await waitUntil { !session.isGenerating })
        }
    }

    @Test func lineOverTheLimitClosesTheConnectionAndLeavesNoFiles() async throws {
        try await withPhoneServer { f, _, path, pairing, _ in
            let phone = try await pairedPhone(path, pairing)
            let session = try await newChat(f, phone)
            // Base64 of 26 MB is over the 32 MB line limit of the Unix socket.
            let huge = ImageUpload(data: Data(count: 26 << 20), typeHint: "image/jpeg")
            _ = await phone.request(.sendImages(text: "x", images: [huge]))
            #expect(await waitUntil { phone.isClosed })
            #expect(storedFiles(f, session).isEmpty)
        }
    }

    @Test func phoneOverTCPAcceptsATenMegabyteUploadLine() async throws {
        try await withPhoneServer { f, server, _, pairing, _ in
            let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, allowLoopbackForTests: true)
            try server.attachListener(listener)
            let port = listener.boundPort
            let code = pairing.newCode()
            // ~10 MB of JPEG: a real image followed by padding the decoder ignores.
            var bytes = jpegData(width: 64, height: 64)
            bytes.append(Data(count: 10 << 20))
            let fd = try await Task.detached { try TCPPhone.dial(port: port) }.value
            defer { close(fd) }
            let pair = RemoteRequest.pair(code: code, device: PhoneDeviceInfo(name: "TCP phone", topic: "app.bismuth.phone"),
                                          minVersion: 2, maxVersion: 2)
            guard case .paired? = try await TCPPhone.request(fd, 1, pair) else { Issue.record("not paired"); return }
            _ = try await TCPPhone.request(fd, 2, .newChat)
            let reply = try await TCPPhone.request(fd, 3, .sendImages(text: "big", images: [ImageUpload(data: bytes, typeHint: "image/jpeg")]))
            #expect(reply == .ok)
            #expect(f.app.current != nil)
        }
    }
}

/// The phone port as the network sees it, before a phone has said who it is.
@MainActor
@Suite struct PhoneGreetingTests {
    private func listen(_ server: ControlServer, timeout: TimeInterval = 10) throws -> TCPListener {
        let listener = TCPListener(addresses: ["127.0.0.1"], port: 0, greetingTimeout: timeout, allowLoopbackForTests: true)
        try server.attachListener(listener)
        return listener
    }

    @Test func aPairedPhoneConnectsWhileStrangersHoldEveryPlace() async throws {
        try await withPhoneServer { _, server, _, pairing, phones in
            let port = try listen(server).boundPort
            let first = try await Task.detached { try TCPPhone.dial(port: port) }.value
            defer { close(first) }
            let code = pairing.newCode()
            let pair = RemoteRequest.pair(code: code, device: PhoneDeviceInfo(name: "TCP phone", topic: "app.bismuth.phone"),
                                          minVersion: 2, maxVersion: 2)
            guard case .paired(let deviceID, let key, _)? = try await TCPPhone.request(first, 1, pair) else {
                Issue.record("not paired"); return
            }
            var strangers: [Int32] = []
            defer { for fd in strangers { close(fd) } }
            for _ in 0 ..< 8 { strangers.append(try await Task.detached { try TCPPhone.dial(port: port) }.value) }
            let again = try await Task.detached { try TCPPhone.dial(port: port) }.value
            defer { close(again) }
            let hello = RemoteRequest.helloPhone(deviceID: deviceID, key: key, minVersion: 2, maxVersion: 2)
            guard case .helloPhone? = try await TCPPhone.request(again, 1, hello) else { Issue.record("kept out"); return }
            #expect(phones.phones.count == 1)
        }
    }

    @Test func linesAfterARefusalAreNotHandled() async throws {
        try await withPhoneServer { _, server, _, pairing, phones in
            let port = try listen(server).boundPort
            let fd = try await Task.detached { try TCPPhone.dial(port: port) }.value
            defer { close(fd) }
            let code = pairing.newCode()
            let pair = RemoteRequest.pair(code: code, device: PhoneDeviceInfo(name: "Late", topic: "app.bismuth.phone"),
                                          minVersion: 2, maxVersion: 2)
            let lines = try Data("nonsense\n".utf8) + ClientMessage(id: 2, request: pair).encodedLine()
            _ = lines.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            try await Task.sleep(for: .milliseconds(300))
            #expect(phones.phones.isEmpty)
            #expect(pairing.redeem(code), "the code was not spent")
        }
    }
}

/// A bare TCP client for one phone connection: one request line out, lines in until its reply.
private enum TCPPhone {
    struct Failed: Error {}

    nonisolated static func dial(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { close(fd); throw Failed() }
        var tv = timeval(tv_sec: 15, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    static func request(_ fd: Int32, _ id: Int, _ request: RemoteRequest) async throws -> RemoteReply? {
        let line = try ClientMessage(id: id, request: request).encodedLine()
        return try await Task.detached { () throws -> RemoteReply? in
            var sent = 0
            try line.withUnsafeBytes { raw in
                while sent < raw.count {
                    let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                    guard n > 0 else { throw Failed() }
                    sent += n
                }
            }
            var buffer = Data()
            var byte = [UInt8](repeating: 0, count: 65536)
            while true {
                while let newline = buffer.firstIndex(of: 10) {
                    let one = buffer[buffer.startIndex..<newline]
                    buffer.removeSubrange(buffer.startIndex...newline)
                    if case .reply(let replyID, let reply)? = try? RemoteProtocol.makeDecoder().decode(ServerMessage.self, from: Data(one)),
                       replyID == id { return reply }
                }
                let n = read(fd, &byte, byte.count)
                guard n > 0 else { return nil }
                buffer.append(contentsOf: byte[0..<n])
            }
        }.value
    }
}

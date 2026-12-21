@testable import BismuthCore
@testable import BismuthKit
import BismuthWire
import Foundation
import ImageIO
import Testing

@MainActor
private struct Rig {
    let phones: PairedPhones
    let pairing: PairingCodes
}

@MainActor
private func withRig(_ body: (AppFixture, URL, Rig) async throws -> Void) async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("control-picture-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let rig = Rig(phones: PairedPhones(file: dir.appendingPathComponent("phones.json"), secrets: MemorySecretStore()),
                  pairing: PairingCodes())
    try await withServer(phones: rig.phones, pairing: rig.pairing) { f, _, path in try await body(f, path, rig) }
}

private struct RigFailed: Error {}

@MainActor
private func pairPhone(_ path: URL, _ rig: Rig, max: Int) async throws -> TestClient {
    let client = try TestClient(path: path)
    let reply = await client.request(.pair(code: rig.pairing.newCode(), device: PhoneDeviceInfo(name: "Test iPhone", topic: "app.bismuth.phone"),
                                           minVersion: 2, maxVersion: max))
    guard case .paired = reply else { throw RigFailed() }
    return client
}

/// A paired phone with the window's chat open, and a tool block in it whose picture file is on disk.
@MainActor
private func phoneWithPicture(_ f: AppFixture, _ path: URL, _ rig: Rig, max: Int = 4,
                              width: Int = 40, height: Int = 30) async throws -> (TestClient, ChatSession, String) {
    let session = try #require(f.app.current)
    let phone = try await pairPhone(path, rig, max: max)
    guard await phone.request(.open(chatID: session.id)) == .ok,
          case .snapshot? = await phone.request(.attach(lastBlocks: 50)) else { throw RigFailed() }
    _ = session.log.appendUser("look")
    let blockID = session.log.appendToolCall(ToolCall(id: "c1", name: "read_file", arguments: [:]))
    let file = try f.app.snapshotStore.save(ComposerImageTests.png(width: width, height: height), chatID: session.id,
                                            blockID: blockID, fileExtension: "png")
    session.log.updateTool(blockID) { $0.snapshotFile = file; $0.status = .done }
    return (phone, session, blockID)
}

private func size(of jpeg: Data) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil), CGImageSourceGetType(source) as String? == "public.jpeg",
          let p = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
    return (w, h)
}

private func changed(_ client: TestClient) -> [ToolBlockRecord] {
    client.events.compactMap {
        if case .blockChanged(let b) = $0, case .tool(_, let r) = b.block { r } else { nil }
    }
}

@MainActor
@Suite struct ControlPictureTests {
    @Test func v4PhoneGetsPictureJPEG() async throws {
        try await withRig { f, path, rig in
            let (phone, _, id) = try await phoneWithPicture(f, path, rig, width: 3000, height: 2000)
            guard case .picture(let blockID, let jpeg)? = await phone.request(.toolPicture(blockID: id)) else {
                Issue.record("no picture"); return
            }
            #expect(blockID == id)
            let s = try #require(size(of: jpeg))
            #expect(max(s.0, s.1) <= 1024)
        }
    }

    @Test func v3PhonePictureRequestsRefused() async throws {
        try await withRig { f, path, rig in
            let (phone, session, id) = try await phoneWithPicture(f, path, rig, max: 3)
            #expect(await phone.request(.toolPicture(blockID: id)) == .refused("Not supported."))
            #expect(await phone.request(.setPictureHidden(blockID: id, hidden: true)) == .refused("Not supported."))
            #expect(session.log.blocks.contains { if case .tool(_, let r) = $0 { r.pictureHidden == nil } else { false } })
        }
    }

    @Test func noChatIsRefused() async throws {
        try await withRig { _, path, rig in
            let phone = try await pairPhone(path, rig, max: 4)
            #expect(await phone.request(.toolPicture(blockID: "x")) == .refused("No chat is open."))
            #expect(await phone.request(.setPictureHidden(blockID: "x", hidden: true)) == .refused("No chat is open."))
        }
    }

    @Test func unpairedClientsGetThePairFirstMessage() async throws {
        try await withRig { _, path, _ in
            // A refusal closes the connection, so each request gets its own.
            let first = try TestClient(path: path)
            #expect(await first.request(.toolPicture(blockID: "x")) == .refused(ControlServer.pairFirst))
            let client = try TestClient(path: path)
            #expect(await client.request(.setPictureHidden(blockID: "x", hidden: true)) == .refused(ControlServer.pairFirst))
        }
    }

    @Test func terminalIsNotServedPictures() async throws {
        try await withRig { _, path, _ in
            let client = try TestClient(path: path)
            _ = await client.hello()
            #expect(await client.request(.toolPicture(blockID: "x")) == .refused("Not supported."))
        }
    }

    @Test func setPictureHiddenFromPhoneHidesOnMac() async throws {
        try await withRig { f, path, rig in
            let (phone, session, id) = try await phoneWithPicture(f, path, rig)
            #expect(await phone.request(.setPictureHidden(blockID: id, hidden: true)) == .ok)
            #expect(pictureHidden(session, id) == true)
            await f.app.flushSaves()
            let saved = try await f.chats.load(session.id)
            let record = try #require(saved.blocks.compactMap { $0.chatBlock }.compactMap { b -> ToolBlockRecord? in
                if case .tool(_, let r) = b { r } else { nil }
            }.first)
            #expect(record.pictureHidden == true)
            #expect(await phone.request(.setPictureHidden(blockID: "nope", hidden: true)) == .refused("That picture is gone."))
        }
    }

    @Test func macHideReachesPhoneAsBlockChanged() async throws {
        try await withRig { f, path, rig in
            let (phone, session, id) = try await phoneWithPicture(f, path, rig)
            session.setPictureHidden(id, hidden: true)
            #expect(await waitUntil { changed(phone).last?.pictureHidden == true })
        }
    }

    @Test func bothDevicesToggleEndOnLastWrite() async throws {
        try await withRig { f, path, rig in
            let (phone, session, id) = try await phoneWithPicture(f, path, rig)
            #expect(await phone.request(.setPictureHidden(blockID: id, hidden: true)) == .ok)
            #expect(await waitUntil { changed(phone).last?.pictureHidden == true })
            session.setPictureHidden(id, hidden: false)
            #expect(pictureHidden(session, id) == nil)
            #expect(await waitUntil { changed(phone).count >= 2 && changed(phone).last?.pictureHidden == nil })
        }
    }

    @Test func pictureFileGoneIsRefused() async throws {
        try await withRig { f, path, rig in
            let (phone, session, id) = try await phoneWithPicture(f, path, rig)
            let file = try #require(pictureFile(session, id))
            try FileManager.default.removeItem(at: f.app.snapshotStore.url(chatID: session.id, file: file))
            #expect(await phone.request(.toolPicture(blockID: id)) == .refused("That picture is gone."))
        }
    }

    @Test func phoneCopyCapsLongestSide() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-copy-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ComposerImageTests.png(width: 3000, height: 2000).write(to: url)
        let s = try #require(PhonePicture.jpeg(at: url).flatMap(size(of:)))
        #expect(s == (1024, 683))
    }

    @Test func phoneCopyNeverEnlarges() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-copy-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        try ComposerImageTests.png(width: 200, height: 100).write(to: url)
        let s = try #require(PhonePicture.jpeg(at: url).flatMap(size(of:)))
        #expect(s == (200, 100))
        #expect(PhonePicture.jpeg(at: url.appendingPathExtension("missing")) == nil)
    }

    @Test func seeThroughPixelsComeBackLight() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("phone-clear-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: url) }
        let ctx = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.clear(CGRect(x: 0, y: 0, width: 8, height: 8))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 8))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.25))
        ctx.fill(CGRect(x: 4, y: 0, width: 4, height: 8))
        let png = NSMutableData()
        let sink = try #require(CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(sink, try #require(ctx.makeImage()), nil)
        #expect(CGImageDestinationFinalize(sink))
        try (png as Data).write(to: url)
        let jpeg = try #require(PhonePicture.jpeg(at: url))
        let image = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) })
        var px = [UInt8](repeating: 0, count: 4)
        let out = try #require(CGContext(data: &px, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        out.draw(image.cropping(to: CGRect(x: 6, y: 3, width: 1, height: 1)) ?? image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(px[0] > 180 && px[1] > 180 && px[2] > 180, "px \(px)")
    }

    @Test func nonToolAndPictureLessBlocksAreGone() async throws {
        try await withRig { f, path, rig in
            let (phone, session, _) = try await phoneWithPicture(f, path, rig)
            let userID = session.log.appendUser("hi")
            let bare = session.log.appendToolCall(ToolCall(id: "c2", name: "read_file", arguments: [:]))
            for id in [userID, bare] {
                #expect(await phone.request(.toolPicture(blockID: id)) == .refused("That picture is gone."))
                #expect(await phone.request(.setPictureHidden(blockID: id, hidden: true)) == .refused("That picture is gone."))
            }
        }
    }

    private func pictureFile(_ session: ChatSession, _ id: String) -> String? {
        for case .tool(let i, let r) in session.log.blocks where i == id { return r.snapshotFile }
        return nil
    }
}

@MainActor
private func pictureHidden(_ session: ChatSession, _ id: String) -> Bool? {
    for case .tool(let i, let r) in session.log.blocks where i == id { return r.pictureHidden }
    return nil
}

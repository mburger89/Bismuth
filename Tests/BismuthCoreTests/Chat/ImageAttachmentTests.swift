import Foundation
import Testing
@testable import BismuthCore

@Suite struct ImageAttachmentTests {
    private func image(_ name: String, text: String? = nil) -> ImageAttachment {
        ImageAttachment(id: UUID(), name: name, file: "\(name).jpg", pixelWidth: 640, pixelHeight: 480,
                        byteCount: 12_345, recognizedText: text)
    }

    @Test func userBlockWithImagesRoundTrips() throws {
        let images = [image("a", text: "hello"), image("b")]
        let rec = ChatRecord(createdAt: Date(timeIntervalSince1970: 1_700_000_000),
                             blocks: [.user(id: "u1", text: "look", images: images)])
        let data = try ChatDates.encoder().encode(rec)
        #expect(String(decoding: data, as: UTF8.self).contains("\"images\""))
        let back = try ChatDates.decoder().decode(ChatRecord.self, from: data)
        #expect(back == rec)
        #expect(back.blocks[0].chatBlock == .user(id: "u1", text: "look", images: images))
        #expect(back.blockExtras.isEmpty)
    }

    @Test func olderUserBlockDecodesWithNoImages() throws {
        let json = """
        {"id":"\(UUID().uuidString)","title":"Old","createdAt":"2026-01-01T00:00:00Z","updatedAt":"2026-01-01T00:00:00Z",
         "version":1,"blocks":[{"kind":"user","id":"u1","text":"hi"},
                               {"kind":"assistant","id":"a2","text":"hello","modelName":"m"}]}
        """
        let rec = try ChatDates.decoder().decode(ChatRecord.self, from: Data(json.utf8))
        #expect(rec.blocks[0].chatBlock == .user(id: "u1", text: "hi", images: []))
        #expect(rec.blockExtras.isEmpty)
    }

    @Test func wireMessageOmitsNilImagePaths() throws {
        let plain = try JSONEncoder().encode(WireMessage(role: "user", content: "hi"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("imagePaths"))
        let with = WireMessage(role: "user", content: "hi", imagePaths: ["/tmp/a.jpg"])
        let data = try JSONEncoder().encode(with)
        #expect(String(decoding: data, as: UTF8.self).contains("\"imagePaths\":[\"\\/tmp\\/a.jpg\"]"))
        #expect(try JSONDecoder().decode(WireMessage.self, from: data) == with)
    }

    @Test func loadResultWithoutCanSeeDecodesFalse() throws {
        let json = #"{"loadMilliseconds":1,"contextLength":4096,"chatTemplateFallback":false}"#
        #expect(try JSONDecoder().decode(LoadResult.self, from: Data(json.utf8)).canSeeImages == false)
        let seen = LoadResult(loadMilliseconds: 1, contextLength: 4096, chatTemplateFallback: false, canSeeImages: true)
        #expect(try JSONDecoder().decode(LoadResult.self, from: JSONEncoder().encode(seen)).canSeeImages)
        #expect(try JSONDecoder().decode(LoadResult.self, from: Data(json.utf8)).imageMaxTokens == nil)
        let capped = LoadResult(loadMilliseconds: 1, contextLength: 4096, chatTemplateFallback: false, canSeeImages: true, imageMaxTokens: 1_280)
        #expect(try JSONDecoder().decode(LoadResult.self, from: JSONEncoder().encode(capped)).imageMaxTokens == 1_280)
    }
}

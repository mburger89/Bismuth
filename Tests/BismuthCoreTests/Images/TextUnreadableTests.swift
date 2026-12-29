import Foundation
import Testing
@testable import BismuthCore

/// A read that fails is not a picture without text. Vision fails for real on a file that holds no picture.
@Suite struct TextUnreadableTests {
    static func brokenPicture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("broken-\(UUID().uuidString).png")
        try Data("not a picture".utf8).write(to: url)
        return url
    }

    @Test func aFailedReadIsNotCalledNoText() async throws {
        let url = try Self.brokenPicture()
        defer { try? FileManager.default.removeItem(at: url) }
        let said = ImagePolicy.textOnlyContent(name: "b.png", recognized: await TextRecognizer.recognize(url), budgetChars: 100)
        #expect(said == "[Text in image \"b.png\" couldn't be read.]")
    }

    private func picture(_ name: String, _ text: String?) -> ImageAttachment {
        var image = ImageAttachment(name: name, file: "\(name).png", pixelWidth: 10, pixelHeight: 10, byteCount: 1)
        image.keepText(text)
        return image
    }

    private func sent(_ images: [ImageAttachment], canSee: Bool) -> String {
        ImagePolicy.userContent(text: "", images: images, asImages: false, canSee: canSee, contextLength: 8_192)
    }

    @Test func aMessageSaysWhichPictureCouldNotBeRead() {
        let images = [picture("bad", nil), picture("blank", "")]
        let expected = "[Text in image \"bad\" couldn't be read.]\n\n[No text found in image \"blank\".]"
        #expect(sent(images, canSee: false) == expected)
        #expect(sent(images, canSee: true) == expected)
    }

    @Test func aVideoThatCouldNotBeReadSaysSoToAModelThatCannotSee() {
        var video = picture("v.mp4", nil)
        video.clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["f"], startsScene: true)])
        #expect(sent([video], canSee: false).hasSuffix("[Text in image \"v.mp4\" couldn't be read.]"))
    }

    /// The failure is kept apart from "no text", so it is never taken for it.
    @Test func aFailedReadIsNotSavedAsNoText() throws {
        let saved = try JSONDecoder().decode(ImageAttachment.self, from: JSONEncoder().encode(picture("bad", nil)))
        #expect(saved.recognizedText == nil && saved.textUnreadable == true)
        var later = saved
        later.keepText("HELLO")
        #expect(later.recognizedText == "HELLO" && later.textUnreadable == nil)
    }

    @Test func aVideoWhoseFramesCouldNotBeReadGivesNoAnswer() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unread-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = VideoClip(seconds: 6, start: 0, end: 6, moments: [VideoMoment(seconds: 0, files: ["gone.jpg"], startsScene: true)])
        let text = try await VideoIntake.readText(clip, chatID: UUID(), store: AttachmentStore(root: root))
        #expect(text == nil)
    }
}

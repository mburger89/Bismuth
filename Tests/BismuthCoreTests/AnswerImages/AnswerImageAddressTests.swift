@testable import BismuthCore
import Foundation
import Testing

@Suite struct AnswerImageAddressTests {
    @Test func webAddresses() {
        #expect(AnswerImageAddress.classify("https://img.test/cat.png") == .web(URL(string: "https://img.test/cat.png")!))
        #expect(AnswerImageAddress.classify("  http://img.test/a.jpg ") == .web(URL(string: "http://img.test/a.jpg")!))
        #expect(AnswerImageAddress.classify("HTTPS://img.test/a.jpg") == .web(URL(string: "HTTPS://img.test/a.jpg")!))
    }

    @Test func localAddresses() {
        #expect(AnswerImageAddress.classify("file:///Users/me/a.png") == .local(URL(fileURLWithPath: "/Users/me/a.png")))
        #expect(AnswerImageAddress.classify("/Users/me/my pic.png") == .local(URL(fileURLWithPath: "/Users/me/my pic.png")))
        #expect(AnswerImageAddress.classify("file://localhost/tmp/a.png") == .local(URL(fileURLWithPath: "/tmp/a.png")))
    }

    @Test func inlineAddresses() {
        let png = Data([1, 2, 3, 4])
        let uri = "data:image/png;base64,\(png.base64EncodedString())"
        #expect(AnswerImageAddress.classify(uri) == .inline(mime: "image/png", data: png))
        #expect(AnswerImageAddress.classify("data:image/png;base64,@@@") == .unsupported)
        #expect(AnswerImageAddress.classify("data:text/html;base64,AAAA") == .unsupported)
        #expect(AnswerImageAddress.classify("data:image/png,rawbytes") == .unsupported)
    }

    @Test func everythingElseIsUnsupported() {
        for raw in ["", "ftp://img.test/a.png", "javascript:alert(1)", "relative/path.png", "//img.test/a.png",
                    "mailto:a@b.c", "file://remote.host/a.png", "~/a.png"] {
            #expect(AnswerImageAddress.classify(raw) == .unsupported, "\(raw)")
        }
    }
}

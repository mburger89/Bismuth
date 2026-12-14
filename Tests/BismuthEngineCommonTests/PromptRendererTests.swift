import BismuthCore
import BismuthEngineCommon
import Testing

@Suite struct PromptRendererTests {
    static let messages = [WireMessage(role: "system", content: "Be brief."), WireMessage(role: "user", content: "Hi")]

    @Test func unparseableTemplateWithoutLegacyFallsBackToChatML() {
        let (prompt, fallback) = PromptRenderer(template: "no known markers {% for %}").render(Self.messages, thinking: true)
        #expect(fallback)
        #expect(prompt == "<|im_start|>system\nBe brief.<|im_end|>\n<|im_start|>user\nHi<|im_end|>\n<|im_start|>assistant\n")
    }

    @Test func legacyHookRendersWhenJinjaCannot() {
        let r = PromptRenderer(template: "{% for %}", legacyRender: { template, messages in "L:\(template.count):\(messages.count)" })
        let (prompt, fallback) = r.render(Self.messages, thinking: true)
        #expect(prompt == "L:9:2")
        #expect(!fallback)
    }

    @Test func jinjaTemplateIgnoresLegacyHook() {
        let template = "{% for m in messages %}[{{ m.role }}]{{ m.content }}{% endfor %}"
        let r = PromptRenderer(template: template, legacyRender: { _, _ in "never" })
        #expect(r.render(Self.messages, thinking: true).prompt == "[system]Be brief.[user]Hi")
    }

    @Test func detectorStillSeesQwenXML() {
        #expect(ToolFormatDetector.detect(template: "<function=x><parameter=y>") == .qwenXML)
    }
}

import BismuthCore
import Foundation
import llama

/// The GGUF engine's legacy template path: llama.cpp's built-in chat templates.
enum LlamaChatTemplate {
    /// Two passes over `llama_chat_apply_template`: the first learns the length, the second fills a buffer of that size.
    /// nil when llama.cpp does not recognise the template.
    static func apply(_ template: String, _ messages: [WireMessage]) -> String? {
        let roles = messages.map { strdup($0.role) }
        let contents = messages.map { strdup($0.content) }
        defer {
            roles.forEach { free($0) }
            contents.forEach { free($0) }
        }
        var chat = (0..<messages.count).map { llama_chat_message(role: UnsafePointer(roles[$0]), content: UnsafePointer(contents[$0])) }
        let total = messages.reduce(0) { $0 + $1.role.utf8.count + $1.content.utf8.count }
        var capacity = max(256, 2 * total)
        var buffer = [CChar](repeating: 0, count: capacity)
        var length = Int(llama_chat_apply_template(template, &chat, chat.count, true, &buffer, Int32(capacity)))
        if length < 0 { return nil }
        if length > capacity {
            capacity = length
            buffer = [CChar](repeating: 0, count: capacity)
            length = Int(llama_chat_apply_template(template, &chat, chat.count, true, &buffer, Int32(capacity)))
            if length < 0 || length > capacity { return nil }
        }
        return buffer.withUnsafeBufferPointer { raw in
            String(decoding: UnsafeRawBufferPointer(start: raw.baseAddress, count: length), as: UTF8.self)
        }
    }
}

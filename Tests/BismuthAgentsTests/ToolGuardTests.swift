import BismuthCore
import Testing
@testable import BismuthAgents

struct ToolGuardTests {
    @Test func guardAllowsOnlyWeb() {
        let claude = ToolGuard(kind: .claude)
        #expect(claude.allows("WebSearch"))
        #expect(claude.allows("WebFetch"))
        for tool in ["Bash", "Read", "Edit", "Task", "", "websearch", "web_search"] {
            #expect(!claude.allows(tool), "\(tool)")
        }
    }

    /// Codex says what it starts by the item's type, so that is what is allowed.
    @Test func codexGuardAllowsItemTypes() {
        let codex = ToolGuard(kind: .codex)
        for type in ["userMessage", "agentMessage", "reasoning", "webSearch", "plan", "contextCompaction"] {
            #expect(codex.allows(type), "\(type)")
        }
        for type in ["commandExecution", "fileChange", "mcpToolCall", "dynamicToolCall", "collabAgentToolCall",
                     "subAgentActivity", "imageView", "imageGeneration", "sleep", "hookPrompt", "functionCallOutput",
                     "enteredReviewMode", "exitedReviewMode", "web_search", "exec", ""] {
            #expect(!codex.allows(type), "\(type)")
        }
        #expect(!ToolGuard(kind: .codex, webSearch: false).allows("webSearch"))
        #expect(ToolGuard(kind: .codex, webSearch: false).allows("agentMessage"))
    }

    @Test func slashIsPlainText() {
        // The programs trim before they look for "/"; U+FEFF counts as space to them.
        for text in ["/logout", "  /logout", "\n/x", "\t\r\n /compact", "\u{FEFF}/logout", "/usr/bin is a folder"] {
            #expect(AgentText.plain(text) == "\u{200B}" + text)
        }
        for text in ["a /b", "hi", "", "  ", "see\n/x"] {
            #expect(AgentText.plain(text) == text)
        }
    }

    @Test func agentNames() {
        #expect(AgentKind.allCases.map(\.name) == ["Claude", "Codex"])
        #expect(AgentKind.allCases.map(\.programName) == ["Claude Code", "Codex"])
        #expect(AgentKind.allCases.map(\.company) == ["Anthropic", "OpenAI"])
    }
}

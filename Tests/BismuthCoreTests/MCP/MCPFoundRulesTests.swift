@testable import BismuthCore
import Foundation
import Testing

@Suite struct MCPFoundRulesTests {
    private let project = "/Users/u/work/p"

    @Test func insideProject() {
        #expect(MCPFoundRules.isInsideProject(command: "\(project)/bin/tool", arguments: [], workingDirectory: nil, project: project))
        #expect(MCPFoundRules.isInsideProject(command: "node", arguments: ["./server.js"], workingDirectory: nil, project: project))
        #expect(MCPFoundRules.isInsideProject(command: "node", arguments: ["--root=\(project)/src"], workingDirectory: nil, project: project))
        #expect(MCPFoundRules.isInsideProject(command: "node", arguments: ["\(project)/../p/x.js"], workingDirectory: nil, project: project))
        #expect(MCPFoundRules.isInsideProject(command: "bin/tool", arguments: [], workingDirectory: nil, project: project))
        #expect(MCPFoundRules.isInsideProject(command: "node", arguments: [], workingDirectory: ".", project: project))
        #expect(MCPFoundRules.isInsideProject(command: "node", arguments: [], workingDirectory: "\(project)/sub", project: project))
    }

    @Test func outsideProject() {
        #expect(!MCPFoundRules.isInsideProject(command: "npx", arguments: ["-y", "@scope/pkg"], workingDirectory: nil, project: project))
        #expect(!MCPFoundRules.isInsideProject(command: "/usr/local/bin/tool", arguments: ["/opt/x.js"], workingDirectory: "/tmp", project: project))
        #expect(!MCPFoundRules.isInsideProject(command: "node", arguments: ["\(project)-other/x.js"], workingDirectory: nil, project: project))
    }

    @Test func relativePathArguments() {
        func inside(_ c: String, _ a: [String]) -> Bool {
            MCPFoundRules.isInsideProject(command: c, arguments: a, workingDirectory: nil, project: project)
        }
        #expect(inside("node", ["dist/index.js"]))
        #expect(inside("python", ["server.py"]))
        #expect(inside("uv", ["run", "src/server.py"]))
        #expect(!inside("npx", ["-y", "@scope/pkg"]))
        #expect(!inside("uvx", ["pkg"]))
        #expect(!inside("npx", ["github:org/repo"]))
        #expect(!inside("npx", ["-y", "npm:pkg"]))
        #expect(!inside("npx", ["mcp-remote", "https://x.example/mcp"]))
    }

    @Test func appBundle() {
        #expect(MCPFoundRules.isAppBundleProgram("/Applications/X.app/Contents/Resources/bin/t"))
        #expect(!MCPFoundRules.isAppBundleProgram("/usr/local/bin/t"))
    }

    @Test func knownAppBound() {
        #expect(MCPFoundRules.isKnownAppBound(command: "node", arguments: ["/opt/homebrew/lib/node_modules/claude-db/dist/mcp/server.js"]))
        #expect(MCPFoundRules.isKnownAppBound(command: "/usr/local/bin/claude-db", arguments: []))
        #expect(!MCPFoundRules.isKnownAppBound(command: "node", arguments: ["/opt/other/server.js"]))
    }

    @Test func protectedLocations() {
        let home = URL(fileURLWithPath: "/Users/u")
        for path in ["/Users/u/Desktop/p", "/Users/u/Documents", "/Users/u/Downloads/a/b",
                     "/Users/u/Library/Mobile Documents/com~apple~CloudDocs/p", "/Volumes/Disk/p"] {
            #expect(MCPFoundRules.isProtectedLocation(path, home: home), "\(path)")
        }
        for path in ["/Users/u/work/p", "/Users/u/DocumentsX/p", "/Users/u/Library/Application Support"] {
            #expect(!MCPFoundRules.isProtectedLocation(path, home: home), "\(path)")
        }
    }

    @Test func cloudStorageAndCaseInsensitiveProtected() {
        let home = URL(fileURLWithPath: "/Users/u")
        for path in ["/Users/u/Library/CloudStorage/Dropbox/p", "/Users/u/documents/p", "/Users/u/DESKTOP",
                     "/Users/U/Library/cloudstorage/x", "/volumes/Disk/p"] {
            #expect(MCPFoundRules.isProtectedLocation(path, home: home), "\(path)")
        }
        #expect(!MCPFoundRules.isProtectedLocation("/Users/u/documentsx/p", home: home))
    }
}

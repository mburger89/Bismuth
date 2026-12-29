@testable import BismuthKit
import Foundation
import MetalUI
import MetalUITesting
import Testing

@MainActor
@Suite struct CommandLineInstallTests {
    private struct Sandbox {
        let root: URL
        let home: URL
        let cli: URL
        var link: URL { home.appendingPathComponent(".local/bin/bismuth") }

        init() throws {
            root = URL(fileURLWithPath: "/private" + NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("bismuth-cli-\(UUID().uuidString)", isDirectory: true)
            home = root.appendingPathComponent("home", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            cli = Self.makeCLI(in: root, app: "Bismuth.app")
        }

        static func makeCLI(in root: URL, app: String) -> URL {
            let url = root.appendingPathComponent("\(app)/Contents/Helpers/bismuth-cli")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\n".utf8))
            return url
        }

        func install(loginPath: String? = nil) -> CommandLineInstall {
            CommandLineInstall(home: home, cliInBundle: cli, loginPath: loginPath)
        }

        func destination() -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) }
        func cleanUp() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func installCreatesSymlink() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        #expect(box.install().state == .notInstalled)
        try box.install().install()
        #expect(box.destination() == box.cli.path)
        #expect(box.install().state == .installed)
    }

    @Test func installReplacesOldBismuthLink() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let old = Sandbox.makeCLI(in: box.root, app: "Old/Bismuth.app")
        try FileManager.default.createDirectory(at: box.link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: box.link, withDestinationURL: old)
        #expect(box.install().state == .pointsElsewhere(old))
        #expect(box.install().linkIsOurs)
        try box.install().install()
        #expect(box.destination() == box.cli.path)
    }

    @Test func installRefusesForeignFile() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try FileManager.default.createDirectory(at: box.link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("mine".utf8).write(to: box.link)
        #expect(throws: CommandLineInstall.Failure.self) { try box.install().install() }
        #expect(try String(contentsOf: box.link, encoding: .utf8) == "mine")
        #expect(throws: CommandLineInstall.Failure.self) { try box.install().uninstall() }
        #expect(try String(contentsOf: box.link, encoding: .utf8) == "mine")
    }

    @Test func installRefusesForeignLink() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try FileManager.default.createDirectory(at: box.link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: box.link.path, withDestinationPath: "/usr/bin/true")
        #expect(throws: CommandLineInstall.Failure.self) { try box.install().install() }
        #expect(box.destination() == "/usr/bin/true")
    }

    @Test func uninstallRemovesOnlyOurLink() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try box.install().install()
        try box.install().uninstall()
        #expect(box.destination() == nil)
        #expect(box.install().state == .notInstalled)
        try box.install().uninstall()
        try FileManager.default.createSymbolicLink(atPath: box.link.path, withDestinationPath: "/usr/bin/true")
        #expect(throws: CommandLineInstall.Failure.self) { try box.install().uninstall() }
        #expect(box.destination() == "/usr/bin/true")
    }

    @Test func missingCLIIsReported() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let missing = CommandLineInstall(home: box.home, cliInBundle: box.root.appendingPathComponent("nope"), loginPath: nil)
        #expect(missing.state == .cliMissing)
        #expect(throws: CommandLineInstall.Failure.self) { try missing.install() }
    }

    @Test func pathHintWhenMissing() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        #expect(box.install(loginPath: "/usr/bin:/bin").pathHint == "export PATH=\"$HOME/.local/bin:$PATH\"  # add to ~/.zprofile")
        #expect(box.install(loginPath: "/usr/bin:\(box.home.path)/.local/bin").pathHint == nil)
        #expect(box.install(loginPath: "/usr/bin:~/.local/bin/").pathHint == nil)
        #expect(box.install(loginPath: nil).pathHint == nil)
    }

    private func has(_ window: TestWindow, id: String) -> Bool { (try? window.element(identifier: id)) != nil }

    @Test func rowShowsState() async throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let cli = box.cli, home = box.home
        let window = try TestWindow(size: Size(width: Pixels(600), height: Pixels(300))) {
            VStack(spacing: 0) { CommandLineInstallRow(home: home, cliInBundle: cli, loginPath: { "/usr/bin" }) }
        }
        window.tick()
        #expect(has(window, id: "settings-cli-install"))
        #expect(has(window, id: "settings-cli-button"))
        #expect(!has(window, id: "settings-cli-path-hint"))
        try window.click(window.element(identifier: "settings-cli-button"))
        try await window.runUntil { has(window, id: "settings-cli-uninstall") && has(window, id: "settings-cli-path-hint") }
        #expect(box.destination() == cli.path)
        try window.click(window.element(identifier: "settings-cli-uninstall"))
        try await window.runUntil { has(window, id: "settings-cli-button") }
        #expect(box.destination() == nil)
    }

    // MARK: Fix round 1

    private func plant(_ box: Sandbox, to target: String) throws {
        try FileManager.default.createDirectory(at: box.link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: box.link.path, withDestinationPath: target)
    }

    @Test func stateLinesForEachState() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let line = CommandLineInstallRow.stateLine
        #expect(line(.notInstalled) == "Not installed.")
        #expect(line(.installed) == "Installed. Type bismuth in any terminal.")
        #expect(line(.pointsElsewhere(box.cli)) == "An older Bismuth\u{2019}s command is installed. Install updates it.")
        #expect(line(.foreign(box.link)) == "~/.local/bin/bismuth is something else, so Bismuth leaves it alone.")
        #expect(line(.cliMissing) == "This copy of Bismuth doesn\u{2019}t include the bismuth command.")
    }

    @Test func danglingOursIsReplacedAndDanglingForeignIsKept() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try plant(box, to: box.root.appendingPathComponent("Gone.app/Contents/Helpers/bismuth-cli").path)
        #expect(box.install().linkIsOurs)
        try box.install().install()
        #expect(box.install().state == .installed)
        try FileManager.default.removeItem(at: box.link)
        try plant(box, to: "/nonexistent/thing")
        #expect(box.install().state == .foreign(URL(fileURLWithPath: "/nonexistent/thing")))
        #expect(throws: CommandLineInstall.Failure.self) { try box.install().install() }
        #expect(box.destination() == "/nonexistent/thing")
    }

    @Test func relativeLinkIsResolved() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try plant(box, to: "../../../Bismuth.app/Contents/Helpers/bismuth-cli")
        #expect(box.install().state == .installed)
        let other = Sandbox.makeCLI(in: box.root, app: "Other.app")
        _ = other
        try plant2(box, "../../../Other.app/Contents/Helpers/bismuth-cli")
        #expect(box.install().state == .pointsElsewhere(box.root.appendingPathComponent("Other.app/Contents/Helpers/bismuth-cli")))
    }

    private func plant2(_ box: Sandbox, _ target: String) throws {
        try FileManager.default.removeItem(at: box.link)
        try plant(box, to: target)
    }

    @Test func binDirectoryMayBeASymlink() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let real = box.root.appendingPathComponent("realbin", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: box.home.appendingPathComponent(".local"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: box.home.appendingPathComponent(".local/bin"), withDestinationURL: real)
        try box.install().install()
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: real.appendingPathComponent("bismuth").path) == box.cli.path)
        try box.install().uninstall()
        #expect(box.destination() == nil)
    }

    @Test func devBuildLinkIsOursAndReplaced() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let dev = box.root.appendingPathComponent(".build/debug/bismuth-cli")
        try FileManager.default.createDirectory(at: dev.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dev.path, contents: Data())
        let devInstall = CommandLineInstall(home: box.home, cliInBundle: dev, loginPath: nil)
        try devInstall.install()
        #expect(devInstall.state == .installed)
        try box.install().install()
        #expect(box.destination() == box.cli.path)
        try devInstall.install()
        try devInstall.uninstall()
        #expect(box.destination() == nil)
    }

    @Test func uninstallWorksWhileCLIMissing() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try box.install().install()
        let missing = CommandLineInstall(home: box.home, cliInBundle: box.root.appendingPathComponent("nope"), loginPath: nil)
        #expect(missing.state == .cliMissing)
        #expect(missing.linkIsOurs)
        try missing.uninstall()
        #expect(box.destination() == nil)
    }

    @Test func installLeavesNoTempLinks() throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        try box.install().install()
        try box.install().install()
        let names = try FileManager.default.contentsOfDirectory(atPath: box.link.deletingLastPathComponent().path)
        #expect(names == ["bismuth"])
    }

    private func script(_ box: Sandbox, _ body: String) throws -> String {
        let url = box.root.appendingPathComponent("fake-shell-\(UUID().uuidString).sh")
        try ("#!/bin/sh\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    @Test func loginPathIgnoresEchoedText() async throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let shell = try script(box, "echo 'welcome back'\nprintf '__BISMUTH_PATH__%s' /a:/b\n")
        #expect(await CommandLineInstall.readLoginPath(shell: shell, arguments: []) == "/a:/b")
    }

    @Test func loginPathIsBoundedWhenAChildHoldsThePipe() async throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let pidFile = box.root.appendingPathComponent("sleeper.pid").path
        let shell = try script(box, "sleep 60 &\necho $! > '\(pidFile)'\nprintf '__BISMUTH_PATH__%s' /a\n")
        let started = Date()
        // Waiting for the pipe to close would end at the timeout, with nil. Both are long: a busy Mac starts the shell late.
        let path = await CommandLineInstall.readLoginPath(shell: shell, arguments: [], timeout: 30)
        #expect(Date().timeIntervalSince(started) < 30)
        #expect(path == "/a")
        let pid = pid_t(try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        var gone = false
        // Under the child's own 60 s: it only goes this soon when it is killed.
        for _ in 0..<200 where !gone {
            gone = kill(pid, 0) != 0
            if !gone { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(gone, "the shell's process group was left running")
    }

    @Test func loginPathTimesOutToNil() async throws {
        let box = try Sandbox()
        defer { box.cleanUp() }
        let shell = try script(box, "sleep 30\n")
        let (path, elapsed) = await Self.timedLoginPath(shell: shell)
        #expect(path == nil)
        #expect(elapsed < 3)
    }

    /// Timed off the main actor, so the limit measures the shell read and not the hop back to a busy main actor.
    private nonisolated static func timedLoginPath(shell: String) async -> (String?, TimeInterval) {
        let started = Date()
        let path = await CommandLineInstall.readLoginPath(shell: shell, arguments: [], timeout: 1)
        return (path, Date().timeIntervalSince(started))
    }
}

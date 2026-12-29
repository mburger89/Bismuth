import Foundation
import MetalUI

/// The Settings row for the `bismuth` command: the install button, the state line and the PATH hint. The login PATH
/// is read once when the window first shows the row, never at launch.
struct CommandLineInstallRow: Component {
    let home: URL
    let cliInBundle: URL
    let loginPath: @Sendable () async -> String?
    @State private var path: String?
    @State private var refresh = 0
    @State private var failure: String?

    init(home: URL, cliInBundle: URL = CommandLineInstall.bundledCLI(),
         loginPath: @escaping @Sendable () async -> String? = { await LoginPathCache.shared.value() }) {
        self.home = home
        self.cliInBundle = cliInBundle
        self.loginPath = loginPath
    }

    static func stateLine(_ state: CommandLineInstall.State) -> String {
        switch state {
        case .notInstalled: "Not installed."
        case .installed: "Installed. Type bismuth in any terminal."
        case .pointsElsewhere: "An older Bismuth\u{2019}s command is installed. Install updates it."
        case .foreign: "~/.local/bin/bismuth is something else, so Bismuth leaves it alone."
        case .cliMissing: "This copy of Bismuth doesn\u{2019}t include the bismuth command."
        }
    }

    var content: some ElementGroup {
        let install = current(refresh)
        let state = install.state
        let hint = state == .installed ? install.pathHint : nil
        let failure = failure
        let loader = loginPath
        VStack(alignment: .leading, spacing: Pixels(4)) {
            SettingsHeader("Command-line tool")
            SettingsCard {
                SettingsRow(title: "bismuth", status: failure ?? Self.stateLine(state),
                            statusInk: failure == nil ? .mutedInk : .errorInk, statusID: "settings-cli-state") {
                    HStack(spacing: Pixels(4)) {
                        if state != .installed {
                            IconButton(.save, help: "Install the bismuth command", id: "settings-cli-button",
                                       isDisabled: !install.canInstall) { run { try install.install() } }
                        }
                        if install.linkIsOurs {
                            IconButton(.remove, help: "Uninstall the bismuth command (removes ~/.local/bin/bismuth)",
                                       id: "settings-cli-uninstall") { run { try install.uninstall() } }
                        }
                    }
                }
                if let hint {
                    SettingsRule()
                    Text(verbatim: hint).font(size: 11).foregroundColor(.mutedInk).textSelection(.enabled)
                        .padding(inset(0, 10))
                        .accessibilityIdentifier("settings-cli-path-hint")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("settings-cli-install")
        .onAppear { if path == nil { Task { path = await loader() } } }
    }

    /// Rebuilt every body; `tick` is read so a change of `refresh` re-reads the disk.
    private func current(_ tick: Int) -> CommandLineInstall {
        CommandLineInstall(home: home, cliInBundle: cliInBundle, loginPath: path)
    }

    private func run(_ action: () throws -> Void) {
        do { try action(); failure = nil } catch { failure = error.localizedDescription }
        refresh += 1
    }
}

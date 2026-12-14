import BismuthCore
import BismuthTerminal
import Darwin
import Dispatch
import Foundation

// The `bismuth` command: attaches to the running Bismuth app over its private socket, starting the app when needed.

let environment = ProcessInfo.processInfo.environment
let output = StandardOutput()

let command: Command
let assumeYes: Bool
switch Arguments.parseInvocation(Array(CommandLine.arguments.dropFirst())) {
case .success(let parsed):
    command = parsed.command
    assumeYes = parsed.assumeYes
case .failure(let problem):
    output.writeError(problem.message + "\n")
    exit(2)
}

let dataDirectory = BismuthPaths.baseDirectory(environment: environment)
let socket = RemoteSocketPath.url(dataDirectory: dataDirectory, temporaryDirectory: FileManager.default.temporaryDirectory)

// Ctrl-C is ours: it stops a running reply or leaves, and never kills the command mid-request.
var session: TerminalSession?
signal(SIGINT, SIG_IGN)
let interrupts = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
interrupts.setEventHandler {
    if let session { session.interrupt() } else { exit(130) }
}
interrupts.resume()

func connectAndStart() async throws -> any RemoteConnection {
    let cli = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    guard let app = Launcher.appExecutable(cliPath: cli, environment: environment) else { throw Launcher.Failure.timedOut }
    let client = try await Launcher.ensureRunning(socket: socket, app: app, environment: environment) {
        output.writeError($0 + "\n")
    }
    return SocketConnection(client)
}

let connection: any RemoteConnection
do {
    if command == .quit {
        // Never start the app just to quit it.
        guard let client = await Launcher.connectToRunning(socket: socket) else {
            output.write("Bismuth is not running.\n")
            exit(0)
        }
        connection = SocketConnection(client)
    } else {
        connection = try await connectAndStart()
    }
} catch Launcher.Failure.launchFailed(let said) {
    let plain = String(String.UnicodeScalarView(said.unicodeScalars.map { $0.value < 0x20 || (0x7F...0x9F).contains($0.value) ? " " : $0 }))
    output.writeError("Couldn't start Bismuth: \(plain)\n")
    exit(1)
} catch {
    output.writeError("Couldn't reach Bismuth. Start the app on the Mac, or set BISMUTH_APP.\n")
    exit(1)
}

let isTTY = isatty(STDOUT_FILENO) != 0
let live = TerminalSession(
    connection: connection, input: StandardInput(), output: output,
    width: { Terminal.width(environment: environment) },
    style: Style.detect(environment: environment, isTTY: isTTY),
    command: command,
    interactive: isatty(STDIN_FILENO) != 0, assumeYes: assumeYes,
    finishRunAtEnd: isatty(STDIN_FILENO) == 0,
    reconnect: { try await connectAndStart() })
session = live
exit(await live.run())

// A scripted stand-in for `claude` and `codex`, used only by the BismuthAgents tests. It reads and writes lines on stdio.
//
// BISMUTH_FAKE_SCRIPT: path of a file with one JSON step per line:
//   {"expect": "text"}        read the next line; it must contain this text, or the fake exits 3
//   {"until": "text"}         read lines until one contains this text
//   {"expectMethod": "x"}     read lines until one has this method; remember its id for "$id"
//   {"send": {...}}           write this object as a line; every string value "$id" is replaced by the remembered id,
//                             and with none remembered the fake exits 3
//   {"sendAll": [{...}]}      write these objects as lines, in one write; no "$id"
//   {"waitFor": "path"}       wait until this file exists; exits 3 after 30 s
//   {"raw": "half a line"}    write this text as it is, with no newline
//   {"sleep": ms}             sleep
//   {"stderr": "text"}        write to stderr
//   {"ignoreSignals": true}   ignore SIGINT and SIGTERM from now on
//   {"hang": true}            sleep forever
//   {"exit": code}            exit
// After the last step the agent exits 0. It also leaves when its parent is gone, whatever it is doing.
// BISMUTH_FAKE_LOG: file that gets every line read. `<log>.args` gets one JSON line per start, with the arguments and
// the names of the environment variables. Both are added to, so a second start keeps what the first one wrote.
import BismuthCore
import Foundation

let environment = ProcessInfo.processInfo.environment

func fail(_ why: String) -> Never {
    FileHandle.standardError.write(Data((why + "\n").utf8))
    exit(3)
}

func append(_ line: String, to path: String) {
    let descriptor = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
    guard descriptor >= 0 else { fail("can't write \(path)") }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    handle.write(Data((line + "\n").utf8))
}

guard let scriptPath = environment["BISMUTH_FAKE_SCRIPT"],
      let script = try? String(contentsOfFile: scriptPath, encoding: .utf8) else { fail("BISMUTH_FAKE_SCRIPT missing") }
let log = environment["BISMUTH_FAKE_LOG"]

let parent = getppid()
Thread.detachNewThread { [parent] in
    while getppid() == parent, parent != 1 { usleep(50_000) }
    exit(0)
}

if let log {
    let start: JSONValue = .object([
        "arguments": .array(CommandLine.arguments.dropFirst().map { .string($0) }),
        "environment": .array(environment.keys.sorted().map { .string($0) }),
    ])
    append(String(decoding: try JSONEncoder().encode(start), as: UTF8.self), to: log + ".args")
}

func write(_ text: String) {
    fputs(text, stdout)
    fflush(stdout)
}

func nextLine() -> String {
    guard let line = readLine() else { fail("stdin closed") }
    if let log { append(line, to: log) }
    return line
}

func substitute(_ value: JSONValue, id: JSONValue?) -> JSONValue {
    switch value {
    case .string("$id"):
        if let id { id } else { fail("no id to put for $id") }
    case .array(let items): .array(items.map { substitute($0, id: id) })
    case .object(let fields): .object(fields.mapValues { substitute($0, id: id) })
    default: value
    }
}

var lastID: JSONValue?
for raw in script.split(separator: "\n") {
    guard let step = try? JSONDecoder().decode([String: JSONValue].self, from: Data(raw.utf8)),
          let (name, value) = step.first else { fail("bad step: \(raw)") }
    switch (name, value) {
    case ("expect", .string(let text)):
        let line = nextLine()
        guard line.contains(text) else { fail("expected \(text)") }
    case ("until", .string(let text)):
        while !nextLine().contains(text) {}
    case ("expectMethod", .string(let method)):
        while true {
            let message = try? JSONDecoder().decode([String: JSONValue].self, from: Data(nextLine().utf8))
            if message?["method"] == .string(method) { lastID = message?["id"]; break }
        }
    case ("send", _):
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        write(String(decoding: try encoder.encode(substitute(value, id: lastID)), as: UTF8.self) + "\n")
    case ("sendAll", .array(let objects)):
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        write(try objects.map { String(decoding: try encoder.encode($0), as: UTF8.self) + "\n" }.joined())
    case ("waitFor", .string(let path)):
        var waited = 0
        while !FileManager.default.fileExists(atPath: path) {
            guard waited < 3000 else { fail("never appeared: \(path)") }
            usleep(10_000)
            waited += 1
        }
    case ("raw", .string(let text)):
        write(text)
    case ("sleep", .number(let milliseconds)):
        usleep(useconds_t(milliseconds * 1000))
    case ("stderr", .string(let text)):
        FileHandle.standardError.write(Data((text + "\n").utf8))
    case ("ignoreSignals", _):
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
    case ("hang", _):
        while true { sleep(3600) }
    case ("exit", .number(let code)):
        exit(Int32(code))
    default:
        fail("bad step: \(raw)")
    }
}
exit(0)

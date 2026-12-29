// One measured run of the interface in a real window, over generated chats and the scripted engine.
// `harness generate <data> [--quick]` writes the data; `harness run <data> <engine> <out.json> [--quick]` measures.
// Only what both sides of the comparison have may be used here.
import AppKit
import BismuthCore
import BismuthKit
import BismuthWire
import Foundation
import MetalUI

/// When the process started, as the kernel has it.
func processStart() -> Date {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
    sysctl(&name, 4, &info, &size, nil, 0)
    let time = info.kp_proc.p_starttime
    return Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_usec) / 1e6)
}

/// User and system time of this process, all its threads; the scripted engine is another process.
func processorMilliseconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func milliseconds(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
    return milliseconds(usage.ru_utime) + milliseconds(usage.ru_stime)
}

func footprintMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}

let arguments = Array(CommandLine.arguments.dropFirst())
let sizes = arguments.contains("--quick") ? Sizes.quick : Sizes()
guard arguments.count >= 2 else { fatalError("usage: harness generate <data> | run <data> <engine> <out>") }
let data = URL(fileURLWithPath: arguments[1], isDirectory: true)
if arguments[0] == "generate" {
    try generate(sizes, in: data)
    exit(0)
}
guard arguments[0] == "run", arguments.count >= 4 else { fatalError("usage: harness run <data> <engine> <out>") }
let out = URL(fileURLWithPath: arguments[3])

// A stuck run must not leave a window behind.
DispatchQueue.global().asyncAfter(deadline: .now() + 600) {
    FileHandle.standardError.write(Data("harness: timed out\n".utf8))
    exit(3)
}

let model = AppModel(
    engine: EngineClient(executable: URL(fileURLWithPath: arguments[2]),
                         environment: ["BISMUTH_FAKE_SCRIPT": try engineScript(sizes)]),
    catalog: ModelCatalog(roots: ModelRoots(extraFolders: [data.appendingPathComponent("models", isDirectory: true)]),
                          cacheFile: data.appendingPathComponent("catalog.json"),
                          projectorIndex: ProjectorIndex(file: data.appendingPathComponent("projectors/index.json"))),
    chatsLoader: { ChatStore(directory: data.appendingPathComponent("chats", isDirectory: true)) },
    settings: SettingsStore(file: data.appendingPathComponent("settings.json")),
    budget: MemoryBudget(physicalBytes: 512 << 30, gpuWorkingSetBytes: 384 << 30),
    permissions: PermissionsStore(file: data.appendingPathComponent("permissions.json"), home: data),
    dataDirectory: data, toolHome: data, projectorsDirectory: data.appendingPathComponent("projectors", isDirectory: true),
    secrets: MemorySecretStore(), serveSecrets: MemorySecretStore(), phoneSecrets: MemorySecretStore(),
    shell: ShellEnvironment(shell: "/usr/bin/false"))
model.adoptSavedGlass(true)

let app = try App()
applyLook(app)   // each side's own themes, as its app sets them (written by compare.sh)
app.preferredColorScheme = .dark
let windowTitle = "Bismuth speed run"
let window = try app.openWindow(title: windowTitle, size: Size(width: Pixels(1100), height: Pixels(750)),
                                windowStyle: .hiddenTitleBar) {
    rootView(app: model)
}
// `openWindow` draws the first frame before it returns.
let firstFrame = Date().timeIntervalSince(processStart()) * 1000
let timing = FrameTiming(capacity: 8192)
window.frameTiming = timing

/// Name, value and unit, in the order the table prints them.
var results: [[String: Any]] = []

@MainActor func note(_ name: String, _ value: Double, _ unit: String) {
    results.append(["name": name, "value": value, "unit": unit])
}

/// The start of a step: everything the process does from here counts, whether or not its frames are timed.
struct Step {
    let frames: UInt64
    let processor: Double
    @MainActor init() {
        frames = timing.framesRecorded
        processor = processorMilliseconds()
    }
}

@MainActor func noteWork(_ name: String, since step: Step) {
    note("\(name): processor time", processorMilliseconds() - step.processor, "ms")
    note("\(name): all frames drawn", Double(timing.framesRecorded - step.frames), "")
}

@MainActor func sleep(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

/// Waits until no frame has been drawn for 0.4 s; an animation that never ends is given up on after 6 s.
@MainActor func settle() async {
    var last = timing.framesRecorded
    var still = 0, waited = 0
    while still < 8, waited < 120 {
        await sleep(50)
        waited += 1
        still = timing.framesRecorded == last ? still + 1 : 0
        last = timing.framesRecorded
    }
}

@MainActor func wait(_ what: String, seconds: Double = 120, _ condition: () -> Bool) async throws {
    let end = Date().addingTimeInterval(seconds)
    while !condition() {
        if Date() > end { throw HarnessError("gave up waiting for \(what)") }
        await sleep(5)
    }
}

@MainActor func samples(since start: UInt64) throws -> [FrameTimingSample] {
    guard timing.framesRecorded - start <= UInt64(timing.capacity) else { throw HarnessError("more frames than the ring holds") }
    return timing.samples.filter { $0.frameIndex >= start }
}

/// Median, 95th percentile and worst of the frames' own time: start to commit, without the wait for a drawable.
@MainActor func noteFrames(_ name: String, _ frames: [FrameTimingSample]) throws {
    let times = frames.map { Double($0.frameDuration - min($0.drawableWait, $0.frameDuration)) / 1e6 }.sorted()
    guard !times.isEmpty else { throw HarnessError("\(name): no frame was drawn (is the screen on and the window in view?)") }
    func at(_ fraction: Double) -> Double { times[max(0, Int((Double(times.count) * fraction).rounded(.up)) - 1)] }
    note("\(name): frames timed", Double(times.count), "")
    note("\(name): frame median", at(0.5), "ms")
    note("\(name): frame 95th", at(0.95), "ms")
    note("\(name): frame worst", times[times.count - 1], "ms")
    let graphics = frames.compactMap { $0.gpuNanos.map { Double($0) / 1e6 } }.sorted()
    if !graphics.isEmpty {
        note("\(name): GPU time median", graphics[(graphics.count - 1) / 2], "ms")
        note("\(name): GPU time 95th", graphics[max(0, Int((Double(graphics.count) * 0.95).rounded(.up)) - 1)], "ms")
    }
}

@MainActor func notePerWord(_ name: String, _ frames: [FrameTimingSample], words: Int) {
    // A frame that was redone did its work twice; the redone part is counted apart.
    let requests = frames.reduce(0) { $0 + $1.work.elementRequests + $1.work.redoneElementRequests }
    let misses = frames.reduce(0) { $0 + $1.work.layoutCacheMisses + $1.work.redoneLayoutCacheMisses }
    note("\(name): element requests per word", Double(requests) / Double(words), "")
    note("\(name): layout misses per word", Double(misses) / Double(words), "")
}

@MainActor func noteMemory(_ step: String) { note("memory after \(step)", footprintMB(), "MB") }

@MainActor func nsWindow() throws -> NSWindow {
    guard let found = NSApp.windows.first(where: { $0.title == windowTitle }) else { throw HarnessError("no window") }
    return found
}

/// A trackpad-style step over the middle of the transcript, handed to the view under it.
@MainActor func scroll(_ points: Int32) throws {
    let target = try nsWindow()
    let point = NSPoint(x: 710, y: 380)
    guard let screen = NSScreen.screens.first,
          let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0)
    else { throw HarnessError("no scroll event") }
    // An event with no window reads its location as the window's own coordinates.
    event.location = CGPoint(x: point.x, y: screen.frame.height - point.y)
    event.timestamp = DispatchTime.now().uptimeNanoseconds
    guard let converted = NSEvent(cgEvent: event), let view = target.contentView?.hitTest(point) else {
        throw HarnessError("nothing to scroll")
    }
    view.scrollWheel(with: converted)
}

@MainActor func key(_ characters: String, code: UInt16 = 0) throws {
    let target = try nsWindow()
    guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: target.windowNumber,
                                       context: nil, characters: characters, charactersIgnoringModifiers: characters,
                                       isARepeat: false, keyCode: code) else { throw HarnessError("no key event") }
    target.sendEvent(event)
}

@MainActor func openChat(_ id: UUID, _ name: String) async throws -> ChatSession {
    let step = Step()
    let start = Date()
    await model.open(id)
    try await wait("\(name) to open") { model.current?.id == id && timing.framesRecorded > step.frames }
    note("open the \(name): first frame", Date().timeIntervalSince(start) * 1000, "ms")
    await settle()
    noteWork("open the \(name)", since: step)
    guard let session = model.current, !session.log.blocks.isEmpty else { throw HarnessError("\(name) is empty") }
    return session
}

/// Types into the message box, then sends, which proves the keys arrived there.
@MainActor func typing(_ name: String, in session: ChatSession) async throws {
    let step = Step()
    let letters = Array("the quiet harbor keeps a paper lantern ")
    for i in 0..<sizes.keys {
        try key(String(letters[i % letters.count]))
        await sleep(30)
    }
    await sleep(100)
    await settle()
    noteWork("typing, \(name)", since: step)
    // Copied after the step's time is read, and once the GPU's times are in.
    let frames = try samples(since: step.frames).filter { $0.inputKind == .key || $0.inputKind == .text }
    guard frames.count >= sizes.keys * 3 / 4 else { throw HarnessError("\(name): only \(frames.count) keystroke frames") }
    try noteFrames("typing, \(name)", frames)
    let count = session.log.blocks.count
    try key("\r", code: 36)
    try await wait("the typed message to be sent", seconds: 10) { session.log.blocks.count > count }
    try await wait("the reply to end") { !session.isGenerating }
    await settle()
    noteMemory("typing, \(name)")
}

/// Sends, and measures until the reply ends. `ready` says when the measured part begins.
@MainActor func stream(_ name: String, in session: ChatSession, ready: () -> Bool) async throws {
    session.send("Tell me about the harbor.")
    try await wait("\(name) to start") { session.isGenerating && ready() }
    let step = Step()
    try await wait("\(name) to end") { !session.isGenerating }
    await sleep(100)
    let last = timing.framesRecorded
    await settle()
    noteWork(name, since: step)
    let frames = try samples(since: step.frames).filter { $0.frameIndex < last }
    let reply = session.log.blocks.reversed().lazy.compactMap { block -> String? in
        if case .assistantText(_, let text, _) = block { text } else { nil }
    }.first ?? ""
    let count = reply.split(whereSeparator: \.isWhitespace).count
    guard count == sizes.replyWords else { throw HarnessError("\(name): the reply has \(count) words") }
    try noteFrames(name, frames)
    notePerWord(name, frames, words: count)
    noteMemory(name)
}

/// Pushes past the end until the transcript moves no further, so that what arrives next is on screen.
@MainActor func scrollToEnd(mustScroll: Bool) async throws {
    let middle = Point(x: Pixels(710), y: Pixels(370))
    func offset() -> Double? { window.speedRunScrollOffset(at: middle) }
    var above = 0.0
    if mustScroll {
        // A step back first: the end must then be further on, which shows that the steps arrive.
        try scroll(300)
        await settle()
        guard let value = offset() else { throw HarnessError("the transcript does not scroll") }
        above = value
    }
    var last = -1.0
    for _ in 0..<20 {
        try scroll(-20_000)
        await settle()
        let now = offset() ?? 0
        if abs(now - last) < 0.5 {
            guard !mustScroll || now > above + 1 else { throw HarnessError("the end of the chat was not reached") }
            return
        }
        last = now
    }
    throw HarnessError("the end of the chat was not reached: it still moves")
}

@MainActor func scrollLongChat() async throws {
    let step = Step()
    for direction: Int32 in [1, -1] {
        for _ in 0..<sizes.scrollSteps {
            try scroll(60 * direction)
            await sleep(16)
        }
    }
    await sleep(100)
    let last = timing.framesRecorded
    await settle()
    noteWork("scrolling, long chat", since: step)
    let wheel = try samples(since: step.frames).filter { $0.inputKind == .wheel && $0.frameIndex < last }
    // Frames that asked for no element would mean nothing moved.
    guard wheel.count >= sizes.scrollSteps, wheel.contains(where: { $0.work.elementRequests > 0 }) else {
        throw HarnessError("scrolling drew only \(wheel.count) frames")
    }
    try noteFrames("scrolling, long chat", wheel)
    noteMemory("scrolling")
}

@MainActor func measure() async throws {
    note("start to first frame", firstFrame, "ms")
    NSApp.activate()
    let target = try nsWindow()
    target.level = .floating
    target.makeKeyAndOrderFront(nil)

    await model.refreshModels()
    await model.refreshChatList()
    guard let entry = model.models.first else { throw HarnessError("no model") }
    // Room for the whole long chat, so that nothing is compacted during a measurement.
    var settings = model.modelSettings(for: entry)
    settings.contextLength = 200_000
    settings.custom = (settings.custom ?? []).union([.contextLength])
    model.updateSettings(settings, for: entry)
    await model.select(model: entry)
    guard model.loadedModelID == entry.id else { throw HarnessError("the scripted model did not load") }
    note("start to chat list and model ready", Date().timeIntervalSince(processStart()) * 1000, "ms")
    await settle()
    note("start: processor time", processorMilliseconds(), "ms")
    noteMemory("start")

    let long = try await openChat(ChatIDs.long, "long chat")
    noteMemory("opening the long chat")
    try await scrollLongChat()
    try await scrollToEnd(mustScroll: true)
    try await stream("streaming, long chat", in: long) { true }
    guard !long.log.blocks.contains(where: { if case .compaction = $0 { true } else { false } }) else {
        throw HarnessError("the long chat was compacted")
    }

    model.newChat()
    guard let fresh = model.current, fresh.id != long.id else { throw HarnessError("no new chat") }
    await settle()
    try await scrollToEnd(mustScroll: false)
    fresh.openTask()
    // Measured from the moment the card holds its eight steps.
    try await stream("streaming, open task card", in: fresh) { fresh.cardState.current.plan.count == 8 }

    let sent = try await openChat(ChatIDs.sent, "chat with many messages")
    try await typing("many sent messages", in: sent)
    let pictures = try await openChat(ChatIDs.pictures, "chat with many pictures")
    try await typing("many sent pictures", in: pictures)
}

Task { @MainActor in
    var status: Int32 = 0
    do {
        try await measure()
        try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted]).write(to: out)
    } catch {
        FileHandle.standardError.write(Data("harness: \(error)\n".utf8))
        status = 1
    }
    await model.shutdown()
    exit(status)
}
app.run()

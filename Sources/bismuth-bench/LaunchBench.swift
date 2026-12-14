import BismuthCore
import CoreGraphics
import Darwin
import Foundation

/// Launch-to-first-frame and idle footprint of built `Bismuth.app` bundles, alternating between them so drift hits each equally.
/// The app is started with the same data directory (the model already chosen as the last used one) and no message is sent.
enum LaunchBench {
    struct App { var label: String; var path: String; var sha: String }
    struct Sample {
        var windowMs: Double?
        var firstFrameMs: Double?
        var appMB: Double
        var helperMB: Double
        var load: Double?
    }

    static func run(_ arguments: [String]) async throws {
        var apps: [App] = []
        var model = ""
        var reps = 5
        var settle = 15.0
        var run = "stage2"
        var note = ""
        var out = "Bench/results/perf-history.jsonl"
        var index = 2
        func value(_ flag: String) throws -> String {
            index += 1
            guard index < arguments.count else { throw BenchRunError("\(flag) needs a value") }
            return arguments[index]
        }
        while index < arguments.count {
            let flag = arguments[index]
            switch flag {
            case "--app":
                let parts = try value(flag).split(separator: ",", omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 3 else { throw BenchRunError("--app needs <label>,<path>,<sha>") }
                apps.append(App(label: parts[0], path: parts[1], sha: parts[2]))
            case "--model": model = (try value(flag) as NSString).expandingTildeInPath
            case "--reps": reps = Int(try value(flag)) ?? 5
            case "--settle": settle = Double(try value(flag)) ?? 15
            case "--run": run = try value(flag)
            case "--note": note = try value(flag)
            case "--out": out = try value(flag)
            default: throw BenchRunError("unknown argument \(flag)")
            }
            index += 1
        }
        guard !apps.isEmpty, !model.isEmpty else { throw BenchRunError("launch needs --app and --model") }

        // One data directory per app, kept across its launches, with the model already chosen.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("bismuth-launch-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let modelID = modelEntryID(for: model)
        for app in apps {
            let dir = scratch.appendingPathComponent(app.label)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("{\"lastModelID\":\"\(modelID)\"}".utf8).write(to: dir.appendingPathComponent("settings.json"))
        }
        // One unrecorded launch each warms the disk cache, the catalog cache and dyld, as a second launch of a real app would be.
        for app in apps { _ = try await launch(app, dataDir: scratch.appendingPathComponent(app.label), settle: settle) }

        var samples: [String: [Sample]] = [:]
        for rep in 0..<reps {
            for app in apps {
                let sample = try await launch(app, dataDir: scratch.appendingPathComponent(app.label), settle: settle)
                samples[app.label, default: []].append(sample)
                print(String(format: "rep %d %@: window %@ ms, first frame %@ ms, app %.1f MB, helper %.1f MB, load %@", rep + 1, app.label,
                             sample.windowMs.map { String(format: "%.0f", $0) } ?? "n/a", sample.firstFrameMs.map { String(format: "%.1f", $0) } ?? "n/a",
                             sample.appMB, sample.helperMB, sample.load.map { String(format: "%.2f", $0) } ?? "n/a"))
            }
        }
        for app in apps {
            let all = samples[app.label] ?? []
            let windows = all.compactMap(\.windowMs)
            let frames = all.compactMap(\.firstFrameMs)
            let apps_ = all.map(\.appMB)
            let helpers = all.map(\.helperMB)
            var metrics: [(String, BenchStats)] = []
            if !windows.isEmpty { metrics.append(("launchToWindowMs", BenchFormat.stats(windows))) }
            if !frames.isEmpty { metrics.append(("windowToFirstFrameMs", BenchFormat.stats(frames))) }
            metrics += [("idleAppFootprintMB", BenchFormat.stats(apps_)), ("idleHelperFootprintMB", BenchFormat.stats(helpers)),
                        ("idleTotalFootprintMB", BenchFormat.stats(zip(apps_, helpers).map { $0 + $1 }))]
            let sd = "sd(window)=\(String(format: "%.1f", standardDeviation(windows))) sd(frame)=\(String(format: "%.2f", standardDeviation(frames))) "
                + "sd(appMB)=\(String(format: "%.2f", standardDeviation(apps_))) "
            let loads = all.compactMap(\.load)
            let loadNote = "loads=[" + loads.map { String(format: "%.1f", $0) }.joined(separator: ",") + "] "
            print("\(app.label): " + metrics.map { String(format: "%@ %.2f [%.2f, %.2f]", $0.0, $0.1.median, $0.1.min, $0.1.max) }.joined(separator: "; "))
            print("\(app.label): \(sd)")
            try BenchRunner.appendHistory(
                out: out, scenario: "app-launch-idle-nemotron", run: run, bismuth: app.sha, load: loads.isEmpty ? nil : BenchFormat.stats(loads).median,
                metrics: metrics, note: "build=\(app.label) reps=\(reps) alternating, release, settle=\(Int(settle))s, no message sent, FRAME_TIMING on both; "
                    + "window=spawn to first on-screen window (2 ms poll), frame=first frame after windowShown mark; " + sd + loadNote + note)
        }
    }

    /// The catalog id LM Studio models get: `lmStudio:<path below the models folder>`.
    static func modelEntryID(for path: String) -> String {
        let root = (NSHomeDirectory() as NSString).appendingPathComponent(".lmstudio/models") + "/"
        return path.hasPrefix(root) ? "lmStudio:" + path.dropFirst(root.count) : "folder:" + path
    }

    private static func launch(_ app: App, dataDir: URL, settle: Double) async throws -> Sample {
        let executable = URL(fileURLWithPath: app.path).appendingPathComponent("Contents/MacOS/Bismuth")
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["BISMUTH_DATA_DIR"] = dataDir.path
        environment["BISMUTH_FRAME_TIMING"] = "1"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? FileManager.default.removeItem(at: dataDir.appendingPathComponent(FrameTimingDump.fileName))
        let load = BenchRunner.currentLoad()
        let start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try process.run()
        let pid = process.processIdentifier
        var windowMs: Double?
        let deadline = start + UInt64(settle * 1_000_000_000)
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
            if windowMs == nil, hasWindow(pid: pid) { windowMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - start) / 1_000_000 }
            let step: UInt64 = windowMs == nil ? 2 : 100
            try await Task.sleep(nanoseconds: step * 1_000_000)
        }
        let helpers = ProcessTable.children(of: pid)
        let appMB = ProcessTable.footprintMB(of: pid)
        let helperMB = helpers.map(ProcessTable.footprintMB(of:)).reduce(0, +)
        // SIGTERM writes the frame dump and exits; the helper is stopped by hand if it outlives the app.
        kill(pid, SIGTERM)
        // Polled, not waitUntilExit: that waits on a run loop this async code does not service and can hang.
        for _ in 0..<100 where process.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        if process.isRunning { kill(pid, SIGKILL) }
        try await Task.sleep(nanoseconds: 500_000_000)
        for helper in helpers where ProcessTable.isRunning(helper) { kill(helper, SIGTERM) }
        var firstFrame: Double?
        if let data = try? Data(contentsOf: dataDir.appendingPathComponent(FrameTimingDump.fileName)),
           let dump = try? FrameTimingDump.decode(data) {
            firstFrame = dump.frames.map(\.tMs).min()
        }
        return Sample(windowMs: windowMs, firstFrameMs: firstFrame, appMB: appMB, helperMB: helperMB, load: load)
    }

    /// Whether the process has a window on screen of a normal size.
    private static func hasWindow(pid: Int32) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        for window in list where (window[kCGWindowOwnerPID as String] as? Int32) == pid {
            if let bounds = window[kCGWindowBounds as String] as? [String: Any],
               let width = bounds["Width"] as? Double, let height = bounds["Height"] as? Double, width >= 400, height >= 300 { return true }
        }
        return false
    }
}

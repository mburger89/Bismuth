// Adapted from Alloy FrameTimingRecorder.swift at ab33606 (FrameRecord and FrameTimingDump from AlloyCore Bench/FrameRecord.swift at dfd4e2f)
import BismuthCore
import Foundation
import MetalUI
#if canImport(AppKit)
import AppKit
#endif

/// Named moments recorded into the frame dump (window shown, load start/end, first token, reply end), on MetalUI's frame clock.
/// Off until `FrameTimingRecorder.install` turns it on; off, `mark` is one lock and a flag check. Preallocated, so a mark
/// allocates nothing in practice. Never logs.
public final class FrameMarkers: @unchecked Sendable {
    public static let shared = FrameMarkers()
    private let lock = NSLock()
    private var enabled = false
    private var originNs: UInt64 = 0
    private var marks: [FrameMarker] = []

    func enable(originNs: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        self.originNs = originNs
        enabled = true
        marks.reserveCapacity(64)
    }

    public func mark(_ name: String) {
        let now = FrameTiming.now()
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        marks.append(FrameMarker(name: name, tMs: Double(now &- originNs) / 1_000_000))
    }

    var origin: UInt64 { lock.lock(); defer { lock.unlock() }; return originNs }
    var recorded: [FrameMarker] { lock.lock(); defer { lock.unlock() }; return marks }
}

/// Records MetalUI's frame timing when the benchmark asks for it, so a slow number can be blamed on Bismuth or on
/// MetalUI. Off unless `BISMUTH_FRAME_TIMING=1`; the dump goes under `BISMUTH_DATA_DIR` (else the data directory).
@MainActor
public enum FrameTimingRecorder {
    public static func record(_ s: FrameTimingSample, origin: UInt64 = 0) -> FrameRecord {
        let kind: String? = s.inputKind.map {
            switch $0 {
            case .key: "key"
            case .text: "text"
            case .pointer: "pointer"
            case .wheel: "wheel"
            case .other: "other"
            }
        }
        var queue: UInt64?
        if let stamp = s.inputTimestamp, let received = s.inputReceived {
            queue = received >= stamp ? received - stamp : 0
        }
        return FrameRecord(tMs: Double(Int64(bitPattern: s.buildStart &- origin)) / 1_000_000, kind: kind, queueNs: queue,
                           buildNs: s.paintEnd >= s.buildStart ? s.paintEnd - s.buildStart : 0,
                           encodeNs: s.commit >= s.paintEnd ? s.commit - s.paintEnd : 0,
                           inputToCommitNs: s.inputToCommit, inputToPresentedNs: s.inputToPresented)
    }

    /// Sets `window.frameTiming` and returns the dump URL when the environment asks for it; otherwise nil. Starts the marker clock
    /// and records `windowShown`.
    public static func install(on window: Window, environment: [String: String]) -> URL? {
        guard environment["BISMUTH_FRAME_TIMING"] == "1" else { return nil }
        // The ring keeps the newest 8192 frames (about 137 s at 60 Hz, 68 s at 120 Hz); older ones are overwritten and the dump
        // reports how many as `droppedFrames`.
        window.frameTiming = FrameTiming(capacity: 8192)
        refreshHz = screenRefreshHz()
        FrameMarkers.shared.enable(originNs: FrameTiming.now())
        FrameMarkers.shared.mark(FrameMarker.windowShown)
        return BismuthPaths.dataDirectory(environment: environment).appendingPathComponent(FrameTimingDump.fileName)
    }

    /// The screen's maximum refresh rate (not the rate the display link actually ran at), read once at install; 0 when unknown.
    private static var refreshHz = 0

    private static func screenRefreshHz() -> Int {
        #if canImport(AppKit)
        NSScreen.main?.maximumFramesPerSecond ?? 0
        #else
        0
        #endif
    }

    public static func write(_ timing: FrameTiming, to url: URL) throws {
        let origin = FrameMarkers.shared.origin
        let samples = timing.samples
        let dump = FrameTimingDump(refreshHz: refreshHz, frames: samples.map { record($0, origin: origin) },
                                   markers: FrameMarkers.shared.recorded, droppedFrames: Int(samples.first?.frameIndex ?? 0))
        try dump.encode().write(to: url, options: .atomic)
    }
}

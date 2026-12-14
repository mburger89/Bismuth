import Foundation

/// One frame's timing as the benchmark harness reads it. Nanoseconds, as integers; `tMs` is when the frame started.
public struct FrameRecord: Codable, Sendable, Equatable {
    /// Milliseconds from app start (the recorder's origin) to the start of the frame.
    public var tMs: Double
    /// "key" | "text" | "pointer" | "wheel" | "other", or nil for a frame no input caused.
    public var kind: String?
    /// Input received minus input timestamp: how long the event waited in the platform's queue.
    public var queueNs: UInt64?
    /// Paint end minus build start: MetalUI layout, prepaint and paint plus Bismuth's body evaluation.
    public var buildNs: UInt64
    /// Commit minus paint end: encoding and submission.
    public var encodeNs: UInt64
    public var inputToCommitNs: UInt64?
    public var inputToPresentedNs: UInt64?

    public init(tMs: Double = 0, kind: String? = nil, queueNs: UInt64? = nil, buildNs: UInt64, encodeNs: UInt64,
                inputToCommitNs: UInt64? = nil, inputToPresentedNs: UInt64? = nil) {
        self.tMs = tMs
        self.kind = kind
        self.queueNs = queueNs
        self.buildNs = buildNs
        self.encodeNs = encodeNs
        self.inputToCommitNs = inputToCommitNs
        self.inputToPresentedNs = inputToPresentedNs
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tMs = try c.decodeIfPresent(Double.self, forKey: .tMs) ?? 0
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        queueNs = try c.decodeIfPresent(UInt64.self, forKey: .queueNs)
        buildNs = try c.decode(UInt64.self, forKey: .buildNs)
        encodeNs = try c.decode(UInt64.self, forKey: .encodeNs)
        inputToCommitNs = try c.decodeIfPresent(UInt64.self, forKey: .inputToCommitNs)
        inputToPresentedNs = try c.decodeIfPresent(UInt64.self, forKey: .inputToPresentedNs)
    }

    /// Build plus encode in milliseconds: what the frame cost the process.
    public var totalMs: Double { Double(buildNs &+ encodeNs) / 1_000_000 }
    public var buildMs: Double { Double(buildNs) / 1_000_000 }
    public var encodeMs: Double { Double(encodeNs) / 1_000_000 }
}

/// A named moment in the run, on the same clock as the frames.
public struct FrameMarker: Codable, Sendable, Equatable {
    public static let windowShown = "windowShown"
    public static let loadStart = "loadStart"
    public static let loadEnd = "loadEnd"
    /// The first streamed token reached the chat.
    public static let replyStart = "replyStart"
    public static let replyEnd = "replyEnd"

    public var name: String
    public var tMs: Double

    public init(name: String, tMs: Double) {
        self.name = name
        self.tMs = tMs
    }
}

/// The `frame-timing.json` file: `{"schemaVersion":2,"refreshHz":120,"frames":[...],"markers":[...]}`.
public struct FrameTimingDump: Sendable, Equatable {
    public static let fileName = "frame-timing.json"

    /// The display's maximum refresh rate when the run started; 0 when unknown.
    public var refreshHz: Int
    public var frames: [FrameRecord]
    public var markers: [FrameMarker]
    /// Frames the recorder's ring overwrote (it keeps the newest samples), so the start of a long run is missing; 0 when none.
    public var droppedFrames: Int

    public init(refreshHz: Int, frames: [FrameRecord], markers: [FrameMarker], droppedFrames: Int = 0) {
        self.droppedFrames = droppedFrames
        self.refreshHz = refreshHz
        self.frames = frames
        self.markers = markers
    }

    private struct File: Codable {
        var schemaVersion: Int
        var refreshHz: Int?
        var frames: [FrameRecord]
        var markers: [FrameMarker]?
        var droppedFrames: Int?
    }

    public func encode() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(File(schemaVersion: 2, refreshHz: refreshHz, frames: frames, markers: markers,
                                        droppedFrames: droppedFrames))
    }

    public static func decode(_ data: Data) throws -> FrameTimingDump {
        let file = try JSONDecoder().decode(File.self, from: data)
        return FrameTimingDump(refreshHz: file.refreshHz ?? 0, frames: file.frames, markers: file.markers ?? [],
                               droppedFrames: file.droppedFrames ?? 0)
    }
}

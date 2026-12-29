import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Finds and stops the processes a shell run started, by a marker rather than by process group.
///
/// A child that calls `setsid` (or a daemon it starts) leaves the run's process group, so `killpg` misses it. Two
/// markers survive that, and a process is a carrier if it shows either:
/// - an open descriptor `markerFD` onto the run's marker file (`run-<uuid>`), which every child inherits. This is
///   the one that works for Apple's own binaries (`sleep`, `perl`): macOS hides the environment of platform
///   binaries from `KERN_PROCARGS2`.
/// - `BISMUTH_RUN=<uuid>` in the environment, for programs that close descriptors but are not platform binaries.
///
/// Limit: a command that deliberately closes descriptor 3 and clears its environment (`env -i` plus a daemoniser
/// that closes fds) escapes the sweep. It stays inside the sandbox, which does not depend on the marker.
public enum ProcessSweep {
    public static let variable = "BISMUTH_RUN"
    /// The descriptor number the marker file is inherited on.
    static let markerFD: Int32 = 3
    static func markerFileName(_ marker: String) -> String { "run-\(marker)" }

    /// A process identified by pid and start time, so a reused pid is never mistaken for it.
    struct Handle: Equatable {
        var pid: pid_t
        var startSeconds: UInt64
        var startMicroseconds: UInt64
    }

    /// Every process of this user whose environment carries `BISMUTH_RUN=<marker>`.
    static func find(marker: String) -> [Handle] {
        #if os(macOS)
        let needle = Array("\(variable)=\(marker)".utf8)
        var listed = proc_listallpids(nil, 0)
        guard listed > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(listed) + 64)
        listed = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard listed > 0 else { return [] }
        var argMax: Int32 = 0
        var size = MemoryLayout<Int32>.size
        var mib: [Int32] = [CTL_KERN, KERN_ARGMAX]
        guard sysctl(&mib, 2, &argMax, &size, nil, 0) == 0, argMax > 0 else { return [] }
        var buffer = [UInt8](repeating: 0, count: Int(argMax))
        let me = getpid()
        var found: [Handle] = []
        for pid in pids.prefix(Int(listed)) where pid > 0 && pid != me {
            var length = buffer.count
            var args: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
            if sysctl(&args, 3, &buffer, &length, nil, 0) != 0 || length <= 4 { length = 0 }
            if (hasMarkerFD(pid, marker: marker) || contains(buffer, length: length, needle: needle)),
               let h = handle(pid) { found.append(h) }
        }
        return found
        #else
        return []
        #endif
    }

    private static func hasMarkerFD(_ pid: pid_t, marker: String) -> Bool {
        #if os(macOS)
        var info = vnode_fdinfowithpath()
        let n = proc_pidfdinfo(pid, markerFD, PROC_PIDFDVNODEPATHINFO, &info, Int32(MemoryLayout<vnode_fdinfowithpath>.size))
        guard n == Int32(MemoryLayout<vnode_fdinfowithpath>.size) else { return false }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
            guard let start = raw.baseAddress else { preconditionFailure("vip_path is a fixed, non-empty buffer") }
            return String(cString: start.assumingMemoryBound(to: CChar.self))
        }
        return path.hasSuffix("/" + markerFileName(marker))
        #else
        return false
        #endif
    }

    /// The pid with its start time, or nil when it is gone.
    static func handle(_ pid: pid_t) -> Handle? {
        #if os(macOS)
        var info = proc_bsdinfo()
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size))
        guard n == Int32(MemoryLayout<proc_bsdinfo>.size) else { return nil }
        return Handle(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
        #else
        return nil
        #endif
    }

    /// Signals only if the pid still names the same process (same start time).
    static func send(_ h: Handle, _ sig: Int32) {
        if handle(h.pid) == h { Darwin.kill(h.pid, sig) }
    }

    /// SIGKILL every carrier, until none is left (bounded).
    public static func killAll(marker: String) {
        for _ in 0..<20 {
            let carriers = find(marker: marker)
            if carriers.isEmpty { return }
            for h in carriers { send(h, SIGKILL) }
            usleep(10_000)
        }
    }

    private static func contains(_ buffer: [UInt8], length: Int, needle: [UInt8]) -> Bool {
        guard length >= needle.count + 4 else { return false }
        // Whole-string match: the marker must start a string (after a NUL) and end at the next NUL.
        var i = 4
        while i + needle.count <= length {
            if buffer[i] == needle[0], i == 0 || buffer[i - 1] == 0,
               buffer[i..<(i + needle.count)].elementsEqual(needle),
               i + needle.count == length || buffer[i + needle.count] == 0 {
                return true
            }
            i += 1
        }
        return false
    }
}

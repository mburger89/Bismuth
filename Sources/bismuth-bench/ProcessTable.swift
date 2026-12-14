import Darwin
import Foundation

/// A read-only view of the process table: names, parents and footprints, through public libproc calls.
enum ProcessTable {
    static func allPIDs() -> [Int32] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(count) + 64)
        let written = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return Array(pids.prefix(Int(max(0, written)))).filter { $0 > 0 }
    }

    static func name(of pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        proc_name(pid, &buffer, UInt32(buffer.count))
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func parent(of pid: Int32) -> Int32? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? Int32(info.pbi_ppid) : nil
    }

    static func children(of pid: Int32) -> [Int32] {
        allPIDs().filter { parent(of: $0) == pid }
    }

    /// Footprints in megabytes (`ri_phys_footprint`), 0 when the process cannot be read.
    static func footprintMB(of pid: Int32) -> Double {
        Double(FootprintSampler.usage(pid: pid).footprint) / 1_048_576
    }

    static func isRunning(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

    /// The WebKit helper processes (`com.apple.WebKit.*`) on the machine, whoever owns them.
    static func webKitProcesses() -> [Int32: String] {
        var found: [Int32: String] = [:]
        for pid in allPIDs() {
            let n = name(of: pid)
            if n.hasPrefix("com.apple.WebKit") { found[pid] = n }
        }
        return found
    }
}

/// Population standard deviation.
func standardDeviation(_ values: [Double]) -> Double {
    guard values.count > 1 else { return 0 }
    let mean = values.reduce(0, +) / Double(values.count)
    return (values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count)).squareRoot()
}

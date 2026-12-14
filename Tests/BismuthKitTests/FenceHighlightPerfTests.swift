@testable import BismuthKit
import Foundation
import MetalUI
import MetalUIMarkdown
import MetalUITesting
import Observation
import Testing

/// What the fence highlighter costs per streamed token. Gated on BISMUTH_PERF=1; prints `PERF fence ...` lines.
/// Each rep prefills a reply holding most of a Swift fence, then appends ~4-character tokens to the end of the still
/// open fence (the worst case: the whole fence is re-lexed per token), and times `window.tick()` (render + layout).
/// `real` is the shipping `MarkdownText`; `harnessOn` / `harnessOff` are an identical copy of its tree with the
/// highlighter on / off, so `harnessOff` vs `harnessOn` isolates the highlighter.
@MainActor @Observable
private final class PerfModel {
    var text = ""
}

private enum Variant: String, CaseIterable { case real, harnessOn, harnessOff }

private struct HarnessReply: Component {
    let model: PerfModel
    let cache: MarkdownCache
    let highlight: Bool

    var content: some ElementGroup {
        let document = cache.document(for: "perf", text: model.text)
        VStack(alignment: .leading, spacing: bismuthMarkdownTheme.blockSpacing) {
            ForEach(document.blocks, id: \.id) { block in
                HarnessBlock(block: block, highlight: highlight).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HarnessBlock: Component, @MainActor Equatable {
    let block: MarkdownBlock
    let highlight: Bool

    var content: some ElementGroup {
        MarkdownBlockView(block).codeHighlighter(highlight ? bismuthCodeHighlighter : nil)
            .markdownTheme(MarkdownTopBlock.theme(blockID: "perf", blockNumber: block.id))
            .equatable()
    }

    static func == (l: HarnessBlock, r: HarnessBlock) -> Bool { l.block == r.block && l.highlight == r.highlight }
}

private struct RealReply: Component {
    let model: PerfModel
    let cache: MarkdownCache

    var content: some ElementGroup {
        MarkdownText(blockID: "perf", text: model.text, cache: cache)
    }
}

@MainActor
@Suite(.enabled(if: ProcessInfo.processInfo.environment["BISMUTH_PERF"] == "1"))
struct FenceHighlightPerfTests {
    /// Realistic Swift of at least `bytes` bytes.
    static func swiftSource(bytes: Int) -> String {
        var out = "import Foundation\n\n"
        var n = 0
        while out.utf8.count < bytes {
            out += """
            /// Handles request \(n) and returns a summary.
            public struct Handler\(n): Sendable, Hashable {
                public let id: Int
                public var name: String = "handler-\(n)"
                private var cache: [String: Int] = [:]

                public init(id: Int) { self.id = id }

                public mutating func process(_ items: [String], limit: Int = \(n % 50 + 10)) throws -> Int {
                    var total = 0
                    for (index, item) in items.enumerated() where index < limit {
                        // Count the characters, skipping empty items.
                        guard !item.isEmpty else { continue }
                        if let hit = cache[item] { total += hit } else {
                            let value = item.count * \(n % 7 + 2) + 0x1F
                            cache[item] = value
                            total += value
                        }
                    }
                    switch total {
                    case 0: throw NSError(domain: "Handler\(n)", code: 1)
                    case 1..<100: return total
                    default: return total / 2
                    }
                }
            }


            """
            n += 1
        }
        return out
    }

    private func percentile(_ sorted: [Double], _ p: Double) -> Double {
        sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))]
    }

    /// Per-token tick times in ms for one rep.
    private func rep(_ variant: Variant, source: String, tokens: Int) throws -> [Double] {
        let model = PerfModel()
        let cache = MarkdownCache()
        let window = try TestWindow(size: Size(width: Pixels(800), height: Pixels(600))) {
            VStack(spacing: 0) {
                switch variant {
                case .real: RealReply(model: model, cache: cache)
                case .harnessOn: HarnessReply(model: model, cache: cache, highlight: true)
                case .harnessOff: HarnessReply(model: model, cache: cache, highlight: false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        let bytes = Array(source.utf8)
        let tail = tokens * 4
        let head = String(decoding: bytes[0..<(bytes.count - tail)], as: UTF8.self)
        model.text = "Here is the code:\n\n```swift\n" + head
        window.tick(); window.tick()
        var times: [Double] = []
        var offset = bytes.count - tail
        for _ in 0..<tokens {
            let piece = String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
            offset += 4
            model.text += piece
            let start = ContinuousClock.now
            window.tick()
            let d = ContinuousClock.now - start
            times.append(Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        return times
    }

    @Test func perTokenCost() throws {
        for kb in [20, 100] {
            let source = Self.swiftSource(bytes: kb * 1024)
            for variant in Variant.allCases {
                _ = try rep(variant, source: source, tokens: 30)   // warm up
                var all: [Double] = []
                for _ in 0..<5 { all += try rep(variant, source: source, tokens: 100) }
                all.sort()
                let median = percentile(all, 0.5), p95 = percentile(all, 0.95), max = all.last!
                print(String(format: "PERF fence %3dKB %-10@ median %.3f p95 %.3f max %.3f ms (n=%d)",
                             kb, variant.rawValue as NSString, median, p95, max, all.count))
            }
        }
    }
}

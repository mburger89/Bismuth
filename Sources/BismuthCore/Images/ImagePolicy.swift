import Foundation

/// What `ChatLog.wireMessages` needs to decide how a message's images are sent.
public struct ImageSendContext: Sendable {
    /// The loaded model can see images.
    public var canSee: Bool
    public var contextLength: Int
    /// The path of the copy of an image that is sent (already scaled; see ``ImagePolicy/sendLongestSide``).
    /// nil when no copy can be sent (its files are gone): the image then goes as text.
    public var path: @Sendable (ImageAttachment) -> String?
    /// The path of the image a `web_look` result carries, from its snapshot file name; nil when the file is gone.
    public var lookPath: @Sendable (String) -> String?

    public init(canSee: Bool, contextLength: Int, path: @escaping @Sendable (ImageAttachment) -> String?,
                lookPath: @escaping @Sendable (String) -> String? = { _ in nil }) {
        self.canSee = canSee
        self.contextLength = contextLength
        self.path = path
        self.lookPath = lookPath
    }

    /// A model that cannot see: every image goes as text.
    public static func textOnly(contextLength: Int) -> ImageSendContext {
        ImageSendContext(canSee: false, contextLength: contextLength) { _ in nil }
    }
}

public enum ImagePolicy {
    public static let defaultLongestSide = 1_344
    /// Recognised text next to an image that goes as an image: 300 tokens.
    public static let seenTextCharacterCap = 1_200
    /// How many user messages with images keep their images as images.
    public static let imageMessageCount = 2

    /// The size the image is sent at: aspect ratio kept, the longest side cut to `longestSide`, never enlarged.
    /// The other side is rounded to the nearest pixel (at least 1), as ImageIO's thumbnail path does.
    static func scaledSize(_ a: ImageAttachment, longestSide: Int) -> (Int, Int) {
        let w = max(1, a.pixelWidth), h = max(1, a.pixelHeight)
        let longest = max(w, h)
        guard longest > longestSide, longestSide >= 1 else { return (w, h) }
        let scale = Double(longestSide) / Double(longest)
        func shrink(_ v: Int) -> Int { v == longest ? longestSide : max(1, Int((Double(v) * scale).rounded())) }
        return (shrink(w), shrink(h))
    }

    /// Tokens the image costs: patches of 28 px (partial patches count whole), plus 4.
    public static func estimatedTokens(_ a: ImageAttachment, longestSide: Int = defaultLongestSide) -> Int {
        let (w, h) = scaledSize(a, longestSide: longestSide)
        return ((w + 27) / 28) * ((h + 27) / 28) + 4
    }

    /// The most one image may cost.
    static func cap(contextLength: Int) -> Int { contextLength / 8 }

    /// 1,344, or the largest longest side whose estimate fits `contextLength / 8`.
    public static func sendLongestSide(_ a: ImageAttachment, contextLength: Int) -> Int {
        let limit = cap(contextLength: contextLength)
        if estimatedTokens(a, longestSide: defaultLongestSide) <= limit { return defaultLongestSide }
        var lo = 1, hi = defaultLongestSide   // estimate(hi) > limit; the answer is the largest side that fits
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if estimatedTokens(a, longestSide: mid) <= limit { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// Tokens a message's images cost when sent as images.
    static func imageTokens(_ images: [ImageAttachment], contextLength: Int) -> Int {
        images.reduce(0) { $0 + estimatedTokens($1, longestSide: sendLongestSide($1, contextLength: contextLength)) }
    }

    /// False when the message being sent needs more than half the context on its own.
    /// A model that can see: its images, in vision tokens (older image messages are demoted to text instead, see
    /// ``imageMessageIndices(in:available:contextLength:)``). A text-only model: the recognised text it will get
    /// (characters / 4, each image capped at the tool-result budget, plus its heading line).
    public static func fits(images: [ImageAttachment], contextLength: Int, canSee: Bool = true) -> Bool {
        if canSee { return imageTokens(images, contextLength: contextLength) <= contextLength / 2 }
        let budget = toolResultBudgetTokens(contextLength: contextLength) * 4
        let characters = images.reduce(0) { total, a in
            let read = (a.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            return total + a.name.count + 40 + min(read?.count ?? 0, budget)
        }
        return characters / 4 <= contextLength / 2
    }

    /// Indices (into `blocks`) of the messages whose images go as images: the two most recent that have images, whether
    /// a user message with attachments or a `web_look` result.
    /// `available` says whether a block's image can be sent at all; a block whose files are gone does not take a slot.
    /// With a `contextLength`, the images that go as images together stay within half of it: the newest message is always
    /// kept, an older one is demoted to text when it would not fit.
    public static func imageMessageIndices(in blocks: [ChatBlock], available: (ChatBlock) -> Bool = { _ in true },
                                           contextLength: Int = 0) -> Set<Int> {
        var found: Set<Int> = []
        var used = 0
        for i in blocks.indices.reversed() {
            guard available(blocks[i]) else { continue }
            let cost: Int
            switch blocks[i] {
            case .user(_, _, let images) where !images.isEmpty: cost = imageTokens(images, contextLength: contextLength)
            case .tool(_, let record) where record.hasModelImage: cost = cap(contextLength: contextLength)
            default: continue
            }
            if contextLength > 0, !found.isEmpty, used + cost > contextLength / 2 { continue }
            found.insert(i)
            used += cost
            if found.count == imageMessageCount { break }
        }
        return found
    }

    /// Whether `block`'s image can be sent: some image of a user message, or a look's snapshot, resolves to a file.
    public static func isSendable(_ block: ChatBlock, _ context: ImageSendContext) -> Bool {
        switch block {
        case .user(_, _, let images): images.contains { context.path($0) != nil }
        case .tool(_, let record): record.snapshotFile.map { context.lookPath($0) != nil } ?? false
        default: true
        }
    }

    /// The content of a user message: text for its images (in attachment order), then the user's own text.
    static func userContent(text: String, images: [ImageAttachment], asImages: Bool, canSee: Bool,
                            contextLength: Int, unavailable: Set<UUID> = []) -> String {
        let budget = toolResultBudgetTokens(contextLength: contextLength) * 4
        var parts: [String] = []
        for a in images {
            let read = (a.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            if asImages && canSee && !unavailable.contains(a.id) {
                if let read { parts.append("[Text read from image \"\(a.name)\":]\n" + String(read.prefix(seenTextCharacterCap))) }
            } else if let read {
                let head = canSee ? "[Earlier image \"\(a.name)\", text read from it:]" : "[Text read from image \"\(a.name)\":]"
                // An older image keeps its place; a text-only model reads it the same way.
                parts.append(head + "\n" + String(read.prefix(budget)))
            } else if a.recognizedText == nil {
                // Recognition had not finished when the message was sent.
                parts.append("[Text in image \"\(a.name)\" wasn't read in time.]")
            } else {
                parts.append("[No text found in image \"\(a.name)\".]")
            }
        }
        if !text.isEmpty { parts.append(text) }
        return parts.joined(separator: "\n\n")
    }
}

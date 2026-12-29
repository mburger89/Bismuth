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
    /// The pixel size of the image a `web_look` or `read_file` result carries, from its snapshot file name; nil when unknown.
    public var lookSize: @Sendable (String) -> (width: Int, height: Int)?
    /// What the pictures cost: the projector's minimum and the engine's counts.
    public var costs: ImageCosts
    /// The moments of a clip attachment that go (scaled copies, frames still on disk), by attachment id; nil when none resolve.
    public var clipMoments: @Sendable (UUID) -> [WireMoment]?
    /// The moments of the video a tool result carries, by the id of its call; nil when none resolve.
    public var toolClipMoments: @Sendable (String) -> [WireMoment]?

    public init(canSee: Bool, contextLength: Int, path: @escaping @Sendable (ImageAttachment) -> String?,
                lookPath: @escaping @Sendable (String) -> String? = { _ in nil },
                lookSize: @escaping @Sendable (String) -> (width: Int, height: Int)? = { _ in nil },
                costs: ImageCosts = ImageCosts(), clipMoments: @escaping @Sendable (UUID) -> [WireMoment]? = { _ in nil },
                toolClipMoments: @escaping @Sendable (String) -> [WireMoment]? = { _ in nil }) {
        self.toolClipMoments = toolClipMoments
        self.clipMoments = clipMoments
        self.canSee = canSee
        self.contextLength = contextLength
        self.path = path
        self.lookPath = lookPath
        self.lookSize = lookSize
        self.costs = costs
    }

    /// A model that cannot see: every image goes as text.
    public static func textOnly(contextLength: Int) -> ImageSendContext {
        ImageSendContext(canSee: false, contextLength: contextLength) { _ in nil }
    }
}

/// What a picture costs in KV cells: what the engine counted for a sent path, else the estimate raised to the projector's minimum.
public struct ImageCosts: Sendable, Equatable {
    /// The projector's image-token minimum; 0 when it has none.
    public var minimum: Int
    /// Pixels one image token covers on a side: 28 for Qwen2/2.5-VL, 32 for Qwen3-VL (patch 16, merged 2 by 2).
    public var tokenPixels: Int
    /// Sent path to the estimate at the size it is sent, before the minimum; used where the caller has no size at hand.
    public var estimated: [String: Int]
    /// Sent path to KV cells, as the engine reported them.
    public var measured: [String: Int]
    /// True when the engine merges a video moment's two frames into one chunk (the load result said so); nil means false.
    public var mergesVideoFrames: Bool?

    /// The most tokens the engine gives one picture; `Int.max` when it says nothing.
    public var maximum: Int

    public init(minimum: Int = 0, measured: [String: Int] = [:], tokenPixels: Int = ImagePolicy.defaultTokenPixels,
                estimated: [String: Int] = [:], maximum: Int = .max, mergesVideoFrames: Bool? = nil) {
        self.maximum = maximum
        self.mergesVideoFrames = mergesVideoFrames
        self.minimum = minimum
        self.tokenPixels = tokenPixels
        self.estimated = estimated
        self.measured = measured
    }

    public func tokens(path: String?, estimate: Int) -> Int {
        path.flatMap { measured[$0] } ?? max(path.flatMap { estimated[$0] } ?? estimate, minimum)
    }

    /// What a video moment's frame costs, without its time: what the engine counted for its first path, else the estimate.
    /// The projector's minimum applies only when the engine sends the frame as a picture.
    public func momentTokens(path: String?, estimate: Int) -> Int {
        if let counted = path.flatMap({ measured[$0] }) { return counted }
        let value = path.flatMap { estimated[$0] } ?? estimate
        return mergesVideoFrames == true ? value : max(value, minimum)
    }
}

public enum ImagePolicy {
    public static let defaultLongestSide = 1_344
    /// Pixels one image token covers on a side when the projector says nothing else (Qwen2/2.5-VL).
    public static let defaultTokenPixels = 28
    /// Recognised text next to an image that goes as an image: 300 tokens.
    public static let seenTextCharacterCap = 1_200
    /// What a tool picture is estimated at when its size is unknown: a 1,344 x 1,344 picture.
    public static let toolPictureEstimate = 2_308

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
    /// `maximum` is the most the engine gives one picture (the MLX Qwen processors stop at 1,280).
    public static func estimatedTokens(_ a: ImageAttachment, longestSide: Int = defaultLongestSide,
                                       tokenPixels: Int = defaultTokenPixels, maximum: Int = .max) -> Int {
        let (w, h) = scaledSize(a, longestSide: longestSide)
        let p = max(1, tokenPixels)
        return min(((w + p - 1) / p) * ((h + p - 1) / p) + 4, maximum)
    }

    /// The most one image may cost.
    static func cap(contextLength: Int) -> Int { contextLength / 8 }

    /// 1,344, or the largest longest side whose estimate fits `contextLength / 8`. A projector `minimum` above that cap
    /// raises the limit to it: shrinking below the minimum saves nothing, as the projector pads to it.
    public static func sendLongestSide(_ a: ImageAttachment, contextLength: Int, minimum: Int = 0,
                                       tokenPixels: Int = defaultTokenPixels) -> Int {
        let limit = max(cap(contextLength: contextLength), minimum)
        if estimatedTokens(a, longestSide: defaultLongestSide, tokenPixels: tokenPixels) <= limit { return defaultLongestSide }
        var lo = 1, hi = defaultLongestSide   // estimate(hi) > limit; the answer is the largest side that fits
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if estimatedTokens(a, longestSide: mid, tokenPixels: tokenPixels) <= limit { lo = mid } else { hi = mid }
        }
        return lo
    }

    /// What a picture is expected to cost: its estimate at the size it is sent, never below the projector's minimum. Estimates
    /// only, never what the engine counted.
    static func pictureEstimate(_ a: ImageAttachment, contextLength: Int, costs: ImageCosts) -> Int {
        let side = sendLongestSide(a, contextLength: contextLength, minimum: costs.minimum, tokenPixels: costs.tokenPixels)
        return max(estimatedTokens(a, longestSide: side, tokenPixels: costs.tokenPixels, maximum: costs.maximum), costs.minimum)
    }

    /// What each video of one message may use, by attachment ID: the smaller of a quarter of the context and half of it, less
    /// what the message's pictures are expected to cost, shared by the number of videos. Never less than one moment at the
    /// smallest size, which is the least a video can send. Worked out from this message alone and from estimates only, so the
    /// same message sends the same frames on every later turn, whatever else is in the chat and whatever the engine counted.
    /// This is the one place it is decided: pricing, the check before sending and the frames that are sent all use it.
    public static func clipBudgets(for images: [ImageAttachment], contextLength: Int, costs: ImageCosts) -> [UUID: Int] {
        let clips = images.filter { $0.clip != nil }
        guard !clips.isEmpty else { return [:] }
        let pictures = images.filter { $0.clip == nil }.reduce(0) { $0 + pictureEstimate($1, contextLength: contextLength, costs: costs) }
        let share = max(0, contextLength / 2 - pictures) / clips.count
        let each = min(ClipPolicy.budget(contextLength: contextLength), share)
        var budgets: [UUID: Int] = [:]
        for clip in clips {
            let least = ClipPolicy.momentTokens(width: clip.pixelWidth, height: clip.pixelHeight, longestSide: ClipPolicy.sides[ClipPolicy.sides.count - 1], costs: costs)
            budgets[clip.id] = max(each, least)
        }
        return budgets
    }

    /// Tokens a message's images cost when sent as images.
    static func imageTokens(_ images: [ImageAttachment], contextLength: Int, minimum: Int = 0,
                            tokenPixels: Int = defaultTokenPixels, maximum: Int = .max, mergesVideoFrames: Bool? = nil) -> Int {
        let costs = ImageCosts(minimum: minimum, tokenPixels: tokenPixels, maximum: maximum, mergesVideoFrames: mergesVideoFrames)
        let budgets = clipBudgets(for: images, contextLength: contextLength, costs: costs)
        return images.reduce(0) {
            if let clip = $1.clip {
                // The moments the plan will send, priced the way the engine takes them.
                let plan = ClipPolicy.plan(clip, width: $1.pixelWidth, height: $1.pixelHeight, contextLength: contextLength, costs: costs,
                                           budget: budgets[$1.id])
                let moment = ClipPolicy.momentTokens(width: $1.pixelWidth, height: $1.pixelHeight, longestSide: plan.longestSide, costs: costs)
                return $0 + plan.moments.count * moment
            }
            let side = sendLongestSide($1, contextLength: contextLength, minimum: minimum, tokenPixels: tokenPixels)
            return $0 + max(estimatedTokens($1, longestSide: side, tokenPixels: tokenPixels, maximum: maximum), minimum)
        }
    }

    /// False when the message being sent needs more than half the context on its own.
    /// A model that can see: its images, in vision tokens (older image messages are demoted to text instead, see
    /// ``imageMessageIndices(in:available:contextLength:)``). A text-only model: the recognised text it will get
    /// (characters / 4, each image capped at the tool-result budget, plus its heading line).
    public static func fits(images: [ImageAttachment], contextLength: Int, canSee: Bool = true, minimum: Int = 0,
                            tokenPixels: Int = defaultTokenPixels, maximum: Int = .max, mergesVideoFrames: Bool? = nil) -> Bool {
        if canSee {
            return imageTokens(images, contextLength: contextLength, minimum: minimum, tokenPixels: tokenPixels, maximum: maximum,
                               mergesVideoFrames: mergesVideoFrames) <= contextLength / 2
        }
        let budget = toolResultBudgetTokens(contextLength: contextLength) * 4
        let characters = images.reduce(0) { total, a in
            let read = (a.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            return total + a.name.count + 40 + min(read?.count ?? 0, budget)
        }
        return characters / 4 <= contextLength / 2
    }

    /// What a block's pictures cost when sent as pictures: each user image its measured count, else its estimate at the
    /// size it is sent (never below the projector's minimum); a tool picture likewise, or ``toolPictureEstimate`` when
    /// its size is not known. 0 for a block without pictures.
    public static func blockCost(_ block: ChatBlock, _ context: ImageSendContext) -> Int {
        let costs = context.costs
        switch block {
        case .user(_, _, let images) where !images.isEmpty:
            let budgets = clipBudgets(for: images, contextLength: context.contextLength, costs: costs)
            return images.reduce(0) { total, a in
                if a.clip != nil { return total + clipCost(a, context, budget: budgets[a.id]) }
                let side = sendLongestSide(a, contextLength: context.contextLength, minimum: costs.minimum, tokenPixels: costs.tokenPixels)
                return total + costs.tokens(path: context.path(a), estimate: estimatedTokens(a, longestSide: side, tokenPixels: costs.tokenPixels, maximum: costs.maximum))
            }
        case .tool(_, let record) where record.hasModelImage:
            guard let file = record.snapshotFile else { return 0 }
            var estimate = toolPictureEstimate
            if let size = context.lookSize(file) {
                let probe = ImageAttachment(name: "", file: file, pixelWidth: size.width, pixelHeight: size.height, byteCount: 0)
                let side = sendLongestSide(probe, contextLength: context.contextLength, minimum: costs.minimum,
                                           tokenPixels: costs.tokenPixels)
                estimate = estimatedTokens(probe, longestSide: side, tokenPixels: costs.tokenPixels, maximum: costs.maximum)
            }
            return costs.tokens(path: context.lookPath(file), estimate: estimate)
        case .tool(_, let record) where record.hasModelClip:
            guard let clip = record.clip else { return 0 }
            let size = ClipPolicy.size(of: clip)
            return momentsCost(context.toolClipMoments(record.call.id), plan: ClipPolicy.toolPlan(clip, contextLength: context.contextLength, costs: costs),
                               width: size.width, height: size.height, costs: costs)
        default:
            return 0
        }
    }

    /// What a user video costs when sent: its resolved moments if there are any, else the moments the plan would send.
    static func clipCost(_ a: ImageAttachment, _ context: ImageSendContext, budget: Int?) -> Int {
        guard let clip = a.clip else { return 0 }
        let plan = ClipPolicy.plan(clip, width: a.pixelWidth, height: a.pixelHeight, contextLength: context.contextLength, costs: context.costs,
                                   budget: budget)
        return momentsCost(context.clipMoments(a.id), plan: plan, width: a.pixelWidth, height: a.pixelHeight, costs: context.costs)
    }

    private static func momentsCost(_ moments: [WireMoment]?, plan: (moments: [Int], longestSide: Int), width: Int, height: Int,
                                    costs: ImageCosts) -> Int {
        let frame = ClipPolicy.frameTokens(width: width, height: height, longestSide: plan.longestSide, costs: costs)
        guard let moments else { return plan.moments.count * (frame + ClipPolicy.timeTokens) }
        return moments.reduce(0) { $0 + costs.momentTokens(path: $1.paths.first, estimate: frame) + ClipPolicy.timeTokens }
    }

    /// Whether a picture message costing `cost` stays a picture when `used` tokens of newer ones already do: the newest
    /// always stays, an older one only while the total stays within half the context. No context length, no limit.
    public static func admits(cost: Int, used: Int, contextLength: Int, isNewest: Bool) -> Bool {
        isNewest || contextLength <= 0 || used + cost <= contextLength / 2
    }

    /// Indices (into `blocks`) of the messages whose images go as images: the newest first, whether a user message with
    /// attachments or a `web_look` result, while together they stay within half of `contextLength` (``admits``).
    /// `available` says whether a block's image can be sent at all; a block whose files are gone is skipped.
    /// `cost` says what a block's pictures cost; without it each costs its estimate, a tool picture ``toolPictureEstimate``.
    public static func imageMessageIndices(in blocks: [ChatBlock], available: (ChatBlock) -> Bool = { _ in true },
                                           contextLength: Int = 0, cost: ((ChatBlock) -> Int)? = nil) -> Set<Int> {
        let price = cost ?? { blockCost($0, ImageSendContext(canSee: true, contextLength: contextLength, path: { _ in nil })) }
        var found: Set<Int> = []
        var used = 0
        for i in blocks.indices.reversed() {
            switch blocks[i] {
            case .user(_, _, let images) where !images.isEmpty: break
            case .tool(_, let record) where record.hasModelImage || record.hasModelClip: break
            default: continue
            }
            guard available(blocks[i]) else { continue }
            let c = price(blocks[i])
            guard admits(cost: c, used: used, contextLength: contextLength, isNewest: found.isEmpty) else { continue }
            found.insert(i)
            used += c
        }
        return found
    }

    /// Whether `block`'s image can be sent: some image of a user message, or a look's snapshot, resolves to a file.
    public static func isSendable(_ block: ChatBlock, _ context: ImageSendContext) -> Bool {
        switch block {
        case .user(_, _, let images):
            images.contains { $0.clip != nil ? !(context.clipMoments($0.id)?.isEmpty ?? true) : context.path($0) != nil }
        case .tool(_, let record) where record.hasModelClip: !(context.toolClipMoments(record.call.id)?.isEmpty ?? true)
        case .tool(_, let record): record.snapshotFile.map { context.lookPath($0) != nil } ?? false
        default: true
        }
    }

    static func unreadableLine(name: String) -> String { "[Text in image \"\(name)\" couldn't be read.]" }

    /// What a text-only model gets for an image: the text read from it, or a note that there was none or that
    /// it couldn't be read (`recognized` is nil).
    public static func textOnlyContent(name: String, recognized: String?, budgetChars: Int) -> String {
        guard let recognized else { return unreadableLine(name: name) }
        let read = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
        if read.isEmpty { return "[No text found in image \"\(name)\".]" }
        return "[Text read from image \"\(name)\":]\n" + String(read.prefix(budgetChars))
    }

    /// The content of a user message: text for its images (in attachment order), then the user's own text.
    static func userContent(text: String, images: [ImageAttachment], asImages: Bool, canSee: Bool,
                            contextLength: Int, unavailable: Set<UUID> = [], momentCounts: [UUID: Int] = [:]) -> String {
        let budget = toolResultBudgetTokens(contextLength: contextLength) * 4
        var parts: [String] = []
        // Pictures first, then videos: the order the engines place them in the prompt.
        for a in images where a.clip == nil {
            let read = (a.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            if asImages && canSee && !unavailable.contains(a.id) {
                if let read { parts.append("[Text read from image \"\(a.name)\":]\n" + String(read.prefix(seenTextCharacterCap))) }
            } else if let read {
                // An older image keeps its place; a text-only model reads it the same way.
                if canSee {
                    parts.append("[Earlier image \"\(a.name)\", text read from it:]\n" + String(read.prefix(budget)))
                } else {
                    parts.append(textOnlyContent(name: a.name, recognized: read, budgetChars: budget))
                }
            } else if a.textUnreadable == true {
                parts.append(unreadableLine(name: a.name))
            } else if a.recognizedText == nil {
                // Recognition had not finished when the message was sent.
                parts.append("[Text in image \"\(a.name)\" wasn't read in time.]")
            } else {
                parts.append("[No text found in image \"\(a.name)\".]")
            }
        }
        for a in images {
            guard let clip = a.clip else { continue }
            let read = (a.recognizedText?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            if asImages && canSee, let n = momentCounts[a.id], n > 0 {
                parts.append(ClipPolicy.shownLine(name: a.name, clip: clip, moments: n))
                if let read { parts.append("[Text read from image \"\(a.name)\":]\n" + String(read.prefix(seenTextCharacterCap))) }
            } else if canSee {
                parts.append(ClipPolicy.earlierLine(name: a.name, clip: clip))
                if let read { parts.append("[Earlier image \"\(a.name)\", text read from it:]\n" + String(read.prefix(budget))) }
            } else {
                parts.append(ClipPolicy.blindLine(name: a.name, clip: clip))
                if a.textUnreadable == true {
                    parts.append(unreadableLine(name: a.name))
                } else if a.recognizedText == nil {
                    parts.append("[Text in image \"\(a.name)\" wasn't read in time.]")
                }
                if let read { parts.append(textOnlyContent(name: a.name, recognized: read, budgetChars: budget)) }
            }
        }
        if !text.isEmpty { parts.append(text) }
        return parts.joined(separator: "\n\n")
    }
}

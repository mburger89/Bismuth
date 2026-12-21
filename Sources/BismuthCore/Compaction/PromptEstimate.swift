import Foundation

/// What the engine reported for the last prompt, with what the chat looked like then.
public struct PromptBaseline: Sendable, Equatable {
    public var promptTokens: Int
    public var blockCount: Int
    public var cardChars: Int
    public var compactionID: String?
    /// `PromptEstimate.fingerprint` of the tools text, system prompt and model the engine counted. A change forces a recount.
    public var fingerprint: Int

    public init(promptTokens: Int, blockCount: Int, cardChars: Int, compactionID: String?, fingerprint: Int = 0) {
        self.fingerprint = fingerprint
        self.promptTokens = promptTokens
        self.blockCount = blockCount
        self.cardChars = cardChars
        self.compactionID = compactionID
    }
}

/// A cheap, conservative size for the next prompt, so the app can compact before the engine reports the context full.
/// Pure functions; the full path may run off the main actor.
public enum PromptEstimate {
    /// Tokens for `chars` characters: characters / 4, rounded up.
    public static func tokens(chars: Int) -> Int { CompactionPlanner.tokens(chars: chars) }

    /// Room kept for the reply.
    public static func replyReserve(contextLength: Int) -> Int { min(2_048, contextLength / 8) }

    /// The prompt size at which Bismuth compacts: the context less the reply reserve. The task card's context line and the
    /// context marks measure against this, so "100%" is when compaction starts. The app's own status meter does not.
    public static func usableLimit(contextLength: Int) -> Int { max(0, contextLength - replyReserve(contextLength: contextLength)) }

    /// How much of the usable limit a prompt of `promptTokens` takes, in whole percent (rounded down, at most 100); nil when
    /// either figure is unknown.
    public static func usedPercent(promptTokens: Int, contextLength: Int) -> Int? {
        let limit = usableLimit(contextLength: contextLength)
        guard promptTokens > 0, limit > 0 else { return nil }
        return min(100, promptTokens * 100 / limit)
    }

    /// Tokens one image may cost when the engine has not counted it: a full-size one, and never more than the context
    /// allows an image. A counted path, and the projector's minimum, come from `ImageCosts`.
    private static func imageTokens(contextLength: Int) -> Int {
        let largest = ImageAttachment(name: "", file: "", pixelWidth: ImagePolicy.defaultLongestSide,
                                      pixelHeight: ImagePolicy.defaultLongestSide, byteCount: 0)
        return min(ImagePolicy.estimatedTokens(largest), ImagePolicy.cap(contextLength: contextLength))
    }

    /// Tokens a message's video moments cost: each one's counted or estimated frame, plus its time. An uncounted moment is
    /// estimated as a 896 x 504 frame.
    private static func clipTokens(_ clips: [[WireMoment]], imageCosts: ImageCosts) -> Int {
        guard !clips.isEmpty else { return 0 }
        let frame = ClipPolicy.frameTokens(width: 896, height: 504, longestSide: 896, costs: imageCosts)
        return clips.reduce(0) { total, clip in
            total + clip.reduce(0) { $0 + imageCosts.momentTokens(path: $1.paths.first, estimate: frame) + ClipPolicy.timeTokens }
        }
    }

    /// Tokens added per message for its role header and end token.
    static let messageOverheadTokens = 8
    /// Tokens added per tool call for the template's call framing (the wrapper, the name and arguments keys).
    static let toolCallFramingTokens = 24
    /// Message text is counted at 115%: code and JSON tokenize denser than characters / 4.
    static let contentMarginPercent = 115
    /// The tool definitions are counted at 8/5 of characters / 4, that is 2.5 characters a token: measured on Nemotron 4B,
    /// the real tool JSON runs about 2.6 characters a token once the preamble is taken out ...
    static let toolsScale = (numerator: 8, denominator: 5)
    /// ... plus the template's own preamble around them.
    static let toolsPreambleTokens = 150

    /// Characters of the tool definitions as the engine receives them: the full serialized JSON. Pass this as `toolsChars`.
    public static func toolsChars(_ specs: [ToolSpec]) -> Int { (try? JSONEncoder().encode(specs).count) ?? 0 }

    /// A key for what the engine's token count included besides the chat: the tools text, the system prompt and the model.
    /// Stable only within a process, which is as long as a baseline lives.
    public static func fingerprint(toolsText: String, systemPrompt: String, modelID: String) -> Int {
        var hasher = Hasher()
        hasher.combine(toolsText)
        hasher.combine(systemPrompt)
        hasher.combine(modelID)
        return hasher.finalize()
    }

    /// Tokens one message costs without its images: `chars` of content, call names and call arguments at the margin, 8 for
    /// the message and 24 for each of its `calls`. The compaction planner counts with this too.
    static func messageTokens(chars: Int, calls: Int = 0) -> Int {
        tokens(chars: chars * contentMarginPercent / 100) + messageOverheadTokens + calls * toolCallFramingTokens
    }

    /// Tokens `messages` cost: each one's content, call names and call arguments (at the margin), 8 per message, 24 per
    /// call, and its images (each at its `imageCosts` price).
    private static func tokens(of messages: ArraySlice<WireMessage>, contextLength: Int, imageCosts: ImageCosts) -> Int {
        var total = 0
        let image = imageTokens(contextLength: contextLength)
        for message in messages {
            var chars = message.content.count + (message.reasoningContent?.count ?? 0)
            let calls = message.toolCalls ?? []
            for call in calls {
                chars += call.name.count + CompactionPlanner.argumentChars(of: ToolCall(id: call.id, name: call.name, arguments: call.arguments))
            }
            total += messageTokens(chars: chars, calls: calls.count)
                + (message.imagePaths ?? []).reduce(0) { $0 + imageCosts.tokens(path: $1, estimate: image) }
                + clipTokens(message.clips ?? [], imageCosts: imageCosts)
        }
        return total
    }

    /// Tokens of what every prompt carries besides the chat's messages: the tool definitions, the system prompt and the live
    /// card, counted the way `estimate` counts them. The compaction planner adds these to what it keeps.
    public static func fixedTokens(toolsChars: Int, systemPrompt: String, cardChars: Int) -> Int {
        toolsTokens(chars: toolsChars) + cardTokens(chars: cardChars)
            + (systemPrompt.isEmpty ? 0 : messageTokens(chars: systemPrompt.count))
    }

    /// Tokens the tool definitions for `specs` cost, the way `estimate` counts them; none when there are none.
    public static func toolsTokens(specs: [ToolSpec]) -> Int { toolsTokens(chars: toolsChars(specs)) }

    /// The JSON size of one spec, as it sits in `toolsChars` of a list.
    public static func specChars(_ spec: ToolSpec) -> Int { (try? JSONEncoder().encode(spec).count) ?? 0 }

    /// `toolsTokens(specs:)` from each spec's `specChars`, without encoding anything: the list adds its brackets and a
    /// comma between specs.
    public static func toolsTokens(specChars: [Int]) -> Int {
        toolsTokens(chars: specChars.reduce(0, +) + max(specChars.count - 1, 0) + 2)
    }

    /// Tokens the tool definitions cost, with a margin; none when there are none.
    private static func toolsTokens(chars: Int) -> Int {
        chars > 0 ? tokens(chars: chars) * toolsScale.numerator / toolsScale.denominator + toolsPreambleTokens : 0
    }

    /// Tokens the card costs; counted with a message's overhead, a safe over-estimate now that it rides inside the newest message.
    private static func cardTokens(chars: Int) -> Int {
        chars > 0 ? tokens(chars: chars * contentMarginPercent / 100) + messageOverheadTokens : 0
    }

    /// The tokens the next prompt will take, plus room for the reply. The prompt part is `estimate - replyReserve`; the
    /// reserve is room for the reply, not a margin.
    ///
    /// With a `baseline` from the engine this is cheap: its count, plus the messages from `newMessagesFrom` on, plus any
    /// growth of the card. It is a whole recount of `messages` when there is no baseline, the newest compaction is not the
    /// one the baseline saw, the chat has fewer blocks than the baseline saw (it was edited), the tools, system prompt or
    /// model changed (`fingerprint`), or `newMessagesFrom` is nil. `toolsChars` is the full serialized tool JSON.
    public static func estimate(messages: [WireMessage], newMessagesFrom: Int?, baseline: PromptBaseline?, toolsChars: Int,
                                card: String?, compactionID: String?, blockCount: Int, contextLength: Int,
                                fingerprint: Int = 0, imageCosts: ImageCosts = ImageCosts()) -> Int {
        let reserve = replyReserve(contextLength: contextLength)
        let cardChars = card?.count ?? 0
        if let baseline, let from = newMessagesFrom, baseline.compactionID == compactionID, baseline.fingerprint == fingerprint,
           blockCount >= baseline.blockCount {
            let added = tokens(of: messages[min(max(from, 0), messages.count)...], contextLength: contextLength, imageCosts: imageCosts)
            let cardGrowth = max(0, cardTokens(chars: cardChars) - cardTokens(chars: baseline.cardChars))
            return baseline.promptTokens + added + cardGrowth + reserve
        }
        return tokens(of: messages[...], contextLength: contextLength, imageCosts: imageCosts) + toolsTokens(chars: toolsChars)
            + cardTokens(chars: cardChars) + reserve
    }

    public static func needsCompaction(_ estimate: Int, contextLength: Int) -> Bool {
        estimate - replyReserve(contextLength: contextLength) > usableLimit(contextLength: contextLength)
    }
}

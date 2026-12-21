import Foundation
import Testing
@testable import BismuthCore

/// Several videos in one message share half the context, so a message that could fit is not refused for them.
@Suite struct ClipBudgetTests {
    static let merging = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280, mergesVideoFrames: true)
    static let plain = ImageCosts(minimum: 1_024, tokenPixels: 32, maximum: 1_280)

    static func video(_ moments: Int = 32) -> ImageAttachment {
        let clip = ClipPolicyTests.clip(moments: moments)
        return ImageAttachment(name: "v.mov", file: "f0a.jpg", pixelWidth: 1920, pixelHeight: 1080, byteCount: 1, clip: clip)
    }

    static func picture() -> ImageAttachment {
        ImageAttachment(name: "p.png", file: "p.png", pixelWidth: 2000, pixelHeight: 2000, byteCount: 1)
    }

    static func message(clips: Int, picture withPicture: Bool) -> [ImageAttachment] {
        (withPicture ? [picture()] : []) + (0..<clips).map { _ in video() }
    }

    static func fits(_ images: [ImageAttachment], context: Int, _ costs: ImageCosts) -> Bool {
        ImagePolicy.fits(images: images, contextLength: context, canSee: true, minimum: costs.minimum, tokenPixels: costs.tokenPixels,
                         maximum: costs.maximum, mergesVideoFrames: costs.mergesVideoFrames)
    }

    /// The least a message can cost: its pictures as estimated, each video as one moment at the smallest size.
    static func leastCost(_ images: [ImageAttachment], context: Int, _ costs: ImageCosts) -> Int {
        ImagePolicy.imageTokens(images.filter { $0.clip == nil }, contextLength: context, minimum: costs.minimum, tokenPixels: costs.tokenPixels,
                                maximum: costs.maximum, mergesVideoFrames: costs.mergesVideoFrames)
            + images.filter { $0.clip != nil }.count
            * ClipPolicy.momentTokens(width: 1920, height: 1080, longestSide: ClipPolicy.sides.last!, costs: costs)
    }

    @Test func everyMessageFitsOrIsRefusedForARealReason() {
        for context in [4_096, 8_192, 32_768, 131_072] {
            for clips in [1, 2, 3, 8] {
                for withPicture in [false, true] {
                    for merges in [true, false] {
                        let costs = merges ? Self.merging : Self.plain
                        let images = Self.message(clips: clips, picture: withPicture)
                        if !Self.fits(images, context: context, costs) {
                            #expect(Self.leastCost(images, context: context, costs) > context / 2,
                                    "refused at \(context) with \(clips) videos, picture \(withPicture), merging \(merges), though the least it costs fits")
                        }
                    }
                }
            }
        }
    }

    @Test func threeVideosFitAtEightThousand() {
        #expect(Self.fits(Self.message(clips: 3, picture: false), context: 8_192, Self.merging))
        #expect(Self.fits(Self.message(clips: 3, picture: true), context: 8_192, Self.merging))
    }

    @Test func oneVideoGetsAQuarterAsBefore() {
        for context in [4_096, 8_192, 32_768, 131_072] {
            for costs in [Self.merging, Self.plain] {
                let video = Self.video()
                let budget = ImagePolicy.clipBudgets(for: [video], contextLength: context, costs: costs)[video.id]
                let before = ClipPolicy.plan(video.clip!, width: 1920, height: 1080, contextLength: context, costs: costs)
                let now = ClipPolicy.plan(video.clip!, width: 1920, height: 1080, contextLength: context, costs: costs, budget: budget)
                #expect(now.moments == before.moments && now.longestSide == before.longestSide, "context \(context)")
            }
        }
    }

    @Test func severalVideosShareHalfAndAPictureComesOffFirst() {
        let three = Self.message(clips: 3, picture: false)
        let budgets = ImagePolicy.clipBudgets(for: three, contextLength: 8_192, costs: Self.merging)
        #expect(Set(budgets.values) == [4_096 / 3])
        // 2000 x 2000 picture: capped at an eighth of the context, 1,024 tokens; two videos share the rest of the half.
        let withPicture = Self.message(clips: 2, picture: true)
        let shared = ImagePolicy.clipBudgets(for: withPicture, contextLength: 8_192, costs: Self.merging)
        #expect(Set(shared.values) == [(4_096 - 1_024) / 2])
        // Many videos in a small context still keep one moment each at the smallest size.
        let many = Self.message(clips: 8, picture: false)
        #expect(Set(ImagePolicy.clipBudgets(for: many, contextLength: 4_096, costs: Self.merging).values) == [4_096 / 2 / 8])
        // An engine that gives every frame the 1,024 minimum: the share (256) is below one moment (1,034), which is kept.
        let least = ClipPolicy.momentTokens(width: 1920, height: 1080, longestSide: 448, costs: Self.plain)
        #expect(least == 1_034)
        #expect(Set(ImagePolicy.clipBudgets(for: many, contextLength: 4_096, costs: Self.plain).values) == [least])
    }

    @Test func aBudgetDoesNotDependOnWhatEngineMeasured() {
        let images = Self.message(clips: 3, picture: true)
        var measured = Self.merging
        measured.measured = ["/x/p.png": 9_999]
        #expect(ImagePolicy.clipBudgets(for: images, contextLength: 8_192, costs: measured)
                == ImagePolicy.clipBudgets(for: images, contextLength: 8_192, costs: Self.merging))
    }
}

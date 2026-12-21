import Foundation
import Testing
@testable import BismuthCore

@Suite struct ClipPolicyTests {
    static func clip(moments n: Int = 32, scenes: Set<Int> = [0], seconds: Double = 64) -> VideoClip {
        let step = seconds / Double(n)
        return VideoClip(seconds: seconds, start: 0, end: seconds, sourcePath: "/x/v.mov",
                         moments: (0..<n).map { VideoMoment(seconds: Double($0) * step, files: ["f\($0)a.jpg", "f\($0)b.jpg"],
                                                            startsScene: scenes.contains($0)) })
    }

    let qwen = ImageCosts(minimum: 1_024, tokenPixels: 32, mergesVideoFrames: true)
    let plain = ImageCosts(minimum: 1_024, tokenPixels: 32)

    @Test func mergedFrameCostsMatchWhatQwenMeasured() {
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 896, costs: qwen) == 448)
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 640, costs: qwen) == 220)
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 448, costs: qwen) == 112)
    }

    @Test func otherEnginesSendOnePictureWithTheMinimum() {
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 448, costs: plain) == 1_024)
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 896, costs: ImageCosts(tokenPixels: 32)) == 28 * 16 + 4)
    }

    @Test func theEnginesPictureMaximumCapsAFrameSentAsAPictureButNotAMergedOne() {
        let capped = ImageCosts(tokenPixels: 32, maximum: 300)
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 896, costs: capped) == 300)
        let merged = ImageCosts(tokenPixels: 32, maximum: 300, mergesVideoFrames: true)
        #expect(ClipPolicy.frameTokens(width: 1920, height: 1080, longestSide: 896, costs: merged) == 448)
    }

    @Test func smallContextTakesEightAtSixForty() {
        let plan = ClipPolicy.plan(Self.clip(), width: 1920, height: 1080, contextLength: 8_192, costs: qwen)
        #expect(plan.longestSide == 640)
        #expect(plan.moments.count == 8)
    }

    @Test func bigContextTakesMoreAtALargerSize() {
        let plan = ClipPolicy.plan(Self.clip(), width: 1920, height: 1080, contextLength: 32_768, costs: qwen)
        #expect(plan.longestSide == 896)
        #expect(plan.moments.count > 8)
    }

    @Test func tinyContextStillSendsOne() {
        let plan = ClipPolicy.plan(Self.clip(), width: 1920, height: 1080, contextLength: 2_048, costs: qwen)
        #expect(plan.longestSide == 448)
        #expect(plan.moments.count >= 1)
        let hopeless = ClipPolicy.plan(Self.clip(), width: 1920, height: 1080, contextLength: 2_048, costs: plain)
        #expect(hopeless.moments.count == 1)
    }

    @Test func aVideoWithOnlyItsFirstSceneStartIsSpreadEvenlyLikeOneWithNone() {
        // VideoFrames marks the first moment of every video as a scene start, so a video with no cuts has exactly one.
        let oneStart = Self.clip(scenes: [0])
        let noStart = Self.clip(scenes: [])
        #expect(ClipPolicy.choose(8, from: oneStart) == ClipPolicy.choose(8, from: noStart))
        #expect(ClipPolicy.choose(8, from: oneStart) == (0..<8).map { 32 * (2 * $0 + 1) / 16 })
        // A scene start other than the first is a real cut and still counts.
        #expect(ClipPolicy.choose(8, from: Self.clip(scenes: [0, 20])).contains(20))
    }

    @Test func shortClipKeepsAllItsMoments() {
        let plan = ClipPolicy.plan(Self.clip(moments: 3), width: 1920, height: 1080, contextLength: 8_192, costs: qwen)
        #expect(plan.moments == [0, 1, 2])
        #expect(plan.longestSide == 896)
    }

    @Test func theSameAnswerEveryTime() {
        let clip = Self.clip(scenes: [0, 5, 9, 20])
        let first = ClipPolicy.plan(clip, width: 1920, height: 1080, contextLength: 8_192, costs: qwen)
        for _ in 0..<5 {
            let again = ClipPolicy.plan(clip, width: 1920, height: 1080, contextLength: 8_192, costs: qwen)
            #expect(again.moments == first.moments && again.longestSide == first.longestSide)
        }
    }

    @Test func measuredCountsDoNotChangeThePlan() {
        let clip = Self.clip(scenes: [0, 5, 9, 20])
        var measured = qwen
        measured.measured = ["/p/f0a.jpg": 9_999, "/p/f1a.jpg": 1]
        measured.estimated = ["/p/f0a.jpg": 7]
        let a = ClipPolicy.plan(clip, width: 1920, height: 1080, contextLength: 8_192, costs: qwen)
        let b = ClipPolicy.plan(clip, width: 1920, height: 1080, contextLength: 8_192, costs: measured)
        #expect(a.moments == b.moments && a.longestSide == b.longestSide)
    }

    @Test func sceneStartsStayFirstLongestScenesFirst() {
        // Scenes at 0 (5 s long), 5 (1 s), 6 (25 s), 31: with room for 2 moments the two longest scenes stay.
        var clip = Self.clip(moments: 32, scenes: [0, 5, 6, 31], seconds: 64)
        clip.moments = clip.moments.enumerated().map { VideoMoment(seconds: Double($0.offset), files: $0.element.files, startsScene: $0.element.startsScene) }
        clip.end = 32
        #expect(ClipPolicy.choose(2, from: clip) == [0, 6])
        let more = ClipPolicy.choose(6, from: clip)
        #expect(more.count == 6)
        #expect([0, 5, 6, 31].allSatisfy(more.contains))
    }

    @Test func gapsAreFilledWhereTheyAreWidest() {
        let clip = Self.clip(moments: 10, scenes: [0, 9], seconds: 10)
        let picked = ClipPolicy.choose(3, from: clip)
        #expect(picked == [0, 4, 9])
    }

    @Test func withoutSceneStartsTheChoiceIsEvenlySpread() {
        let clip = Self.clip(moments: 32, scenes: [])
        #expect(ClipPolicy.choose(1, from: clip) == [16])
        #expect(ClipPolicy.choose(2, from: clip) == [8, 24])
        #expect(ClipPolicy.choose(3, from: clip) == [5, 16, 26])
        #expect(ClipPolicy.choose(8, from: clip) == [2, 6, 10, 14, 18, 22, 26, 30])
        #expect(ClipPolicy.choose(32, from: clip) == Array(0..<32))
    }

    @Test func aToolClipIsPlannedFromItsOwnSizeOrTheDefault() {
        var clip = Self.clip(moments: 32, scenes: [])
        let fallback = ClipPolicy.toolPlan(clip, contextLength: 32_768, costs: qwen)
        clip.pixelWidth = 1440
        clip.pixelHeight = 1080
        let fourThree = ClipPolicy.toolPlan(clip, contextLength: 32_768, costs: qwen)
        // 16:9 at 896 is 448 tokens a frame (+10 for the time): 17 moments. 4:3 is 896 x 672, 588: 13.
        #expect(fallback.longestSide == 896 && fallback.moments.count == 17)
        #expect(fourThree.longestSide == 896 && fourThree.moments.count == 13)
        let direct = ClipPolicy.plan(clip, width: 1440, height: 1080, contextLength: 32_768, costs: qwen)
        #expect(direct.moments == fourThree.moments)
    }

    @Test func timeText() {
        #expect(ClipPolicy.timeText(12.4) == "0:12")
        #expect(ClipPolicy.timeText(75) == "1:15")
        #expect(ClipPolicy.timeText(7_325) == "2:02:05")
    }
}

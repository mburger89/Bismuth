import BismuthCore
import Foundation

/// How a paused reply went on.
enum LoopPauseChoice: Sendable { case continued, steered, stopped }

extension ChatSession {
    /// What the chat keeps, and what the phone and the terminal get: what happened.
    static let repeatingNotice = "The model is repeating itself."
    static let samePageNotice = "The model keeps opening the same page."
    /// Asked after it, only while the reply is paused.
    static let pauseQuestion = "Let it go on?"

    /// Resumes a paused reply with Continue. Does nothing when the reply is not paused.
    public func continueReply() {
        resumeLoopPause(.continued)
    }

    /// Resumes the pause with `choice`, once; nothing when no pause is waiting.
    /// Between a resume and the next wait (a steer whose pictures don't fit keeps the reply paused) the answer is held for the
    /// next wait, so a Continue or a steer in that gap is not lost.
    func resumeLoopPause(_ choice: LoopPauseChoice) {
        guard let waiting = loopPause else {
            if pausedNoticeID != nil, loopPauseEarly != .stopped { loopPauseEarly = choice }
            return
        }
        loopPause = nil
        waiting.resume(returning: choice)
    }

    /// Holds the reply at a loop until the user answers: the notice goes into the chat, the engine is free, and the wait counts
    /// like an approval wait (Mac awake, chat marked as waiting). Returns once Continue, a steer or a stop resumed it.
    /// Typing a message steers; a stop leaves `stopRequested` set for the caller.
    func pauseForLoop(turn: inout ToolTurn, app: AppModel) async {
        let samePage = turn.pauseSamePage
        turn.pauseSamePage = false
        // A steer that is already waiting takes the place of the pause.
        if queue.hasSteering, appendSteers() {
            turn.loopGuard = LoopGuard()
            turn.repeatPrime = nil
            return
        }
        guard !stopRequested else { return }
        loopPauseEarly = nil
        log.appendNotice(.info, samePage ? Self.samePageNotice : Self.repeatingNotice)
        pausedSamePage = samePage
        pausedNoticeID = log.blocks.last?.id
        app.persist(self)
        // The engine is free while the reply waits.
        if holdsTurn { releaseEngineTurn(app) }
        claimPaused = true
        app.sleepGuard.approvalWaitStarted()
        app.approvalsChanged(id, waiting: true)
        var stopped = false
        while true {
            let choice = await withCheckedContinuation { (c: CheckedContinuation<LoopPauseChoice, Never>) in
                if stopRequested {
                    c.resume(returning: .stopped)
                } else if let early = loopPauseEarly {
                    loopPauseEarly = nil
                    c.resume(returning: early)
                } else {
                    loopPause = c
                }
            }
            if choice == .stopped { stopped = true; break }
            if choice == .continued { break }
            // A steer whose pictures don't fit stays queued, and the reply stays paused.
            if appendSteers() {
                turn.loopGuard = LoopGuard()
                turn.repeatPrime = nil
                break
            }
        }
        // Continue, a steer and every stop end the wait here, so this is the one place it is cleared.
        loopPause = nil
        loopPauseEarly = nil
        pausedNoticeID = nil
        app.sleepGuard.approvalWaitEnded()
        app.approvalsChanged(id, waiting: !approvals.isEmpty)
        if !stopped, claimPaused {
            claimPaused = false
            showWaitForEngine(app)
            _ = await takeEngineTurn(app, atFront: true)
        }
    }
}

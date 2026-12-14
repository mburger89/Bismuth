@testable import BismuthEngine
import BismuthEngineCommon
import Testing

@Suite struct CancelFlagsTests {
    @Test func cancelAfterRegisterIsSeen() {
        let flags = CancelFlags()
        flags.register("a")
        flags.cancel("a")
        #expect(flags.isCancelled("a"))
    }

    /// The RPC layer hands a request to a Task while a following notification is handled inline, so the cancel can
    /// reach us before the generate's id is registered.
    @Test func cancelBeforeRegisterIsRemembered() {
        let flags = CancelFlags()
        flags.cancel("early")
        flags.register("early")
        #expect(flags.isCancelled("early"))
    }

    @Test func finishClearsEverything() {
        let flags = CancelFlags()
        flags.register("a")
        flags.cancel("a")
        flags.finish("a")
        #expect(!flags.isCancelled("a"))
        flags.register("a")
        #expect(!flags.isCancelled("a"))
    }

    @Test func rememberedCancelsAreBounded() {
        let flags = CancelFlags()
        for index in 0..<40 { flags.cancel("old\(index)") }
        flags.register("old0")
        #expect(!flags.isCancelled("old0"))
        flags.register("old39")
        #expect(flags.isCancelled("old39"))
    }

    @Test func unrelatedIdIsNotCancelled() {
        let flags = CancelFlags()
        flags.cancel("x")
        flags.register("y")
        #expect(!flags.isCancelled("y"))
    }
}

import Foundation
import os
import Testing

/// Removes the folders a test made with ``ScratchFolders/note(_:)`` when the test ends, also after a failure or a thrown
/// `#require`, where the test never reaches its own clean-up.
struct ScratchFolders: TestTrait, SuiteTrait, TestScoping {
    private final class Made: Sendable {
        let folders = OSAllocatedUnfairLock<[URL]>(initialState: [])
    }

    @TaskLocal private static var made: Made?

    var isRecursive: Bool { true }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        let made = Made()
        defer {
            for folder in made.folders.withLock({ $0 }) { try? FileManager.default.removeItem(at: folder) }
        }
        try await Self.$made.withValue(made, operation: function)
    }

    static func note(_ folder: URL) { made?.folders.withLock { $0.append(folder) } }
}

import Darwin
import Foundation
import Testing
@testable import BismuthTerminal

@Suite struct ConsoleTests {
    @Test func standardInputYieldsLinesAndEnds() async {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        let reader = StandardInput(descriptor: fds[0])
        let text = "first\r\nsecond\nlast without newline"
        _ = text.withCString { write(fds[1], $0, strlen($0)) }
        close(fds[1])
        var lines: [String] = []
        for await line in reader.lines { lines.append(line) }
        #expect(lines == ["first", "second", "last without newline"])
        close(fds[0])
    }

    @Test func pausedInputReadsNothingUntilResumed() async throws {
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        let reader = StandardInput(descriptor: fds[0])
        reader.pause()
        _ = "typed\n".withCString { write(fds[1], $0, 6) }
        try await Task.sleep(for: .milliseconds(300))
        // Still unread: the pipe holds the bytes for whoever has the terminal.
        var available: Int32 = 0
        ioctl(fds[0], 0x4004667F, &available)  // FIONREAD
        #expect(available == 6)
        reader.resume()
        var iterator = reader.lines.makeAsyncIterator()
        #expect(await iterator.next() == "typed")
        close(fds[1])
        close(fds[0])
    }
}

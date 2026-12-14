// bismuth-bench: measures Bismuth's engine (and optionally LM Studio) on one model file.
import BismuthCore
import Foundation

// `bismuth-bench frames <frame-timing.json> [--hz N]` reports dropped frames per window (startup, load, streaming) from a dump.
if CommandLine.arguments.count >= 3, CommandLine.arguments[1] == "frames" {
    do {
        let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        var hz: Int?
        if let i = CommandLine.arguments.firstIndex(of: "--hz") {
            guard i + 1 < CommandLine.arguments.count, let value = Int(CommandLine.arguments[i + 1]), (1...1000).contains(value) else {
                FileHandle.standardError.write(Data("error: --hz needs an integer from 1 to 1000\n".utf8))
                exit(2)
            }
            hz = value
        }
        print(FrameAnalyzer.format(FrameAnalyzer.analyze(try FrameTimingDump.decode(data), refreshHz: hz)))
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}

Cleanup.shared.installSignalHandlers()

// `bismuth-bench browse ...` runs inside an AppKit application and never returns; `launch` times built app bundles.
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "browse" {
    BrowseBench.start(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "images" {
    ImagesBench.start(CommandLine.arguments)
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "steps" {
    do {
        try await StepsBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "appcost" {
    do {
        try AppCostBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "terminal" {
    do {
        try await TerminalBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "compact" {
    do {
        try await CompactionBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "mcp" {
    do {
        try await MCPBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "serve" {
    do {
        try await ServeBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n".utf8))
        exit(2)
    }
}
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "launch" {
    do {
        try await LaunchBench.run(CommandLine.arguments)
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("error: \(error)\n\(BenchOptions.usage)\n".utf8))
        exit(2)
    }
}

do {
    let options = try BenchOptions.parse(Array(CommandLine.arguments.dropFirst()))
    let passed = try await BenchRunner.run(options)
    exit(passed ? 0 : 1)
} catch let error as BenchOptions.ParseError {
    FileHandle.standardError.write(Data("error: \(error)\n\(BenchOptions.usage)\n".utf8))
    exit(2)
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(2)
}

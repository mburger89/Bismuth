import BismuthEngineMLX
import Foundation

if CommandLine.arguments.contains("--self-test") {
    exit(MLXSelfTest.run() ? 0 : 1)
}
await MLXEngineServer.run()

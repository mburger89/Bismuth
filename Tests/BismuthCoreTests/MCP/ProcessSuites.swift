import Testing

/// The suites that start the fake MCP server run one after another under this parent, never alongside
/// each other: under parallel load their timing checks and child counts flaked. Other suites still run in parallel.
@Suite(.serialized) enum ProcessSuites {}

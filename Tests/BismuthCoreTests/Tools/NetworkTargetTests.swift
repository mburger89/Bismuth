import Foundation
import Testing
@testable import BismuthCore

@Suite struct NetworkTargetTests {
    private func local(_ s: String) -> Bool { NetworkTarget.isLocalLiteral(URL(string: s)!) }

    @Test func literalsAndNames() {
        for s in ["http://localhost/", "http://LOCALHOST:3000/", "http://printer.local/", "http://127.0.0.1/",
                  "http://127.1/", "http://10.0.0.5/", "http://172.16.0.1/", "http://172.31.255.1/",
                  "http://192.168.1.1/", "http://169.254.1.1/", "http://[::1]/", "http://[fc00::1]/",
                  "http://[fd12::1]/", "http://[fe80::1]/", "http://[::ffff:192.168.1.1]/", "http://2130706433/"] {
            #expect(local(s), "\(s)")
        }
        for s in ["http://example.com/", "http://8.8.8.8/", "http://172.32.0.1/", "http://172.15.0.1/",
                  "http://192.169.0.1/", "http://[2606:4700::1111]/", "http://localhost.example.com/"] {
            #expect(!local(s), "\(s)")
        }
    }

    @Test func sharedAndThisNetworkRanges() {
        for s in ["http://100.64.0.0/", "http://100.127.255.255/", "http://0.1.2.3/", "http://[::ffff:100.64.0.1]/"] {
            #expect(local(s), "\(s)")
        }
        for s in ["http://100.63.255.255/", "http://100.128.0.0/", "http://1.0.0.0/"] {
            #expect(!local(s), "\(s)")
        }
    }

    @Test func namesGoThroughTheResolver() async {
        let url = URL(string: "http://box.test/")!
        #expect(await NetworkTarget.isLocal(url, resolver: { $0 == "box.test" }))
        #expect(await !NetworkTarget.isLocal(url, resolver: { _ in false }))
        // A literal never reaches the resolver, and `resolve: false` never calls it.
        #expect(await NetworkTarget.isLocal(URL(string: "http://localhost/")!, resolver: { _ in false }))
        #expect(await !NetworkTarget.isLocal(url, resolve: false, resolver: { _ in true }))
        #expect(await NetworkTarget.$resolver.withValue({ _ in true }) { await NetworkTarget.isLocal(url) })
    }

    @Test func aSlowLookupCountsAsLocal() async {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let slow: NetworkTarget.Resolver = { _ in
            _ = gate.wait(timeout: .now() + 30)
            return false
        }
        #expect(await NetworkTarget.isLocal(URL(string: "http://slow.test/")!, timeout: .milliseconds(50), resolver: slow))
    }

    @Test func originsCompareHostAndPort() {
        func origin(_ s: String) -> String? { NetworkTarget.origin(of: URL(string: s)!) }
        #expect(origin("http://Box.test./a") == origin("http://box.test:80/b"))
        #expect(origin("http://127.1:3000/") == origin("http://127.0.0.1:3000/"))
        #expect(origin("http://box.test/") != origin("https://box.test/"))
        #expect(origin("http://localhost:3000/") != origin("http://localhost:3001/"))
    }
}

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

    @Test func resolvesLocalhostName() async {
        // "localhost" is literal; a made-up name does not resolve and is not local.
        #expect(await NetworkTarget.isLocal(URL(string: "http://localhost/")!))
        #expect(await !NetworkTarget.isLocal(URL(string: "http://no-such-host.invalid/")!))
    }
}

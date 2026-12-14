import Foundation
import Testing
@testable import BismuthCore

@Suite("ServeGuard")
struct ServeGuardTests {
    private func req(_ method: String = "GET", _ headers: [String: String] = [:]) -> HTTPRequest {
        var h = ["host": "127.0.0.1:11535"]
        for (k, v) in headers { h[k.lowercased()] = v }
        return HTTPRequest(method: method, path: "/v1/models", headers: h)
    }

    @Test("both Host forms pass", arguments: ["127.0.0.1:11535", "localhost:11535", "LocalHost:11535"])
    func goodHosts(_ host: String) {
        #expect(ServeGuard.check(req("GET", ["Host": host]), port: 11535, requiredKey: nil) == nil)
    }

    @Test("other Host values get 403", arguments: ["evil.com:11535", "127.0.0.1:1", "127.0.0.1", "localhost", "127.0.0.1.evil.com:11535"])
    func badHosts(_ host: String) {
        #expect(ServeGuard.check(req("GET", ["Host": host]), port: 11535, requiredKey: nil)?.status == 403)
    }

    @Test func missingHostGets403() {
        var r = req()
        r.headers["host"] = nil
        #expect(ServeGuard.check(r, port: 11535, requiredKey: nil)?.status == 403)
    }

    @Test func foreignOriginGets403() {
        let e = ServeGuard.check(req("GET", ["Origin": "https://evil.com"]), port: 11535, requiredKey: nil)
        #expect(e?.status == 403)
        #expect(e?.type == "invalid_request_error")
    }

    @Test func nullOriginGets403() {
        #expect(ServeGuard.check(req("GET", ["Origin": "null"]), port: 11535, requiredKey: nil)?.status == 403)
    }

    @Test("same-host Origin passes", arguments: ["http://127.0.0.1:11535", "http://localhost:11535"])
    func sameHostOrigin(_ origin: String) {
        #expect(ServeGuard.check(req("GET", ["Origin": origin]), port: 11535, requiredKey: nil) == nil)
    }

    @Test func wrongPortOriginGets403() {
        #expect(ServeGuard.check(req("GET", ["Origin": "http://localhost:3000"]), port: 11535, requiredKey: nil)?.status == 403)
    }

    @Test func textPlainPostGets415() {
        let e = ServeGuard.check(req("POST", ["Content-Type": "text/plain"]), port: 11535, requiredKey: nil)
        #expect(e?.status == 415)
    }

    @Test func postWithoutContentTypeGets415() {
        #expect(ServeGuard.check(req("POST"), port: 11535, requiredKey: nil)?.status == 415)
    }

    @Test func jsonWithCharsetPasses() {
        let r = req("POST", ["Content-Type": "application/json; charset=utf-8"])
        #expect(ServeGuard.check(r, port: 11535, requiredKey: nil) == nil)
        #expect(ServeGuard.check(req("POST", ["Content-Type": "Application/JSON"]), port: 11535, requiredKey: nil) == nil)
    }

    @Test func optionsGets403() {
        #expect(ServeGuard.check(req("OPTIONS"), port: 11535, requiredKey: nil)?.status == 403)
    }

    @Test func missingKeyGets401() {
        let e = ServeGuard.check(req(), port: 11535, requiredKey: "bismuth-abc")
        #expect(e?.status == 401)
        #expect(e?.code == "invalid_api_key")
        #expect(e?.type == "invalid_request_error")
    }

    @Test func wrongKeyGets401() {
        #expect(ServeGuard.check(req("GET", ["Authorization": "Bearer nope"]), port: 11535, requiredKey: "bismuth-abc")?.status == 401)
        #expect(ServeGuard.check(req("GET", ["Authorization": "bismuth-abc"]), port: 11535, requiredKey: "bismuth-abc")?.status == 401)
    }

    @Test func rightBearerPasses() {
        #expect(ServeGuard.check(req("GET", ["Authorization": "Bearer bismuth-abc"]), port: 11535, requiredKey: "bismuth-abc") == nil)
    }

    @Test func noKeyRequiredIgnoresAuthorization() {
        #expect(ServeGuard.check(req("GET", ["Authorization": "Bearer whatever"]), port: 11535, requiredKey: nil) == nil)
    }

    @Test func errorBodyShape() throws {
        let e = ServeError.unauthorized()
        let obj = try #require(JSONSerialization.jsonObject(with: e.body()) as? [String: Any])
        let inner = try #require(obj["error"] as? [String: Any])
        #expect(inner["code"] as? String == "invalid_api_key")
        #expect(inner["type"] as? String == "invalid_request_error")
        #expect(inner["param"] is NSNull)
        #expect(inner["message"] is String)
        #expect(ServeError.overloaded().retryAfter == 5)
        #expect(ServeError.modelNotFound("x").message == "Bismuth has no model called \"x\". Ask GET /v1/models for the list.")
    }
}

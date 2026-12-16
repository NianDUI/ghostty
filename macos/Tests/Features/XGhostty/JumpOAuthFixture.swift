#if JMS_SMOKE
import Foundation

private final class OfflineFixture: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
}

/// In-process OAuth responses. No access token or login page leaves the test process.
final class JumpOAuthFixture: URLProtocol {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { fatalError() }
        precondition(url.host == "example.invalid" && url.scheme == "https")
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let policy = ["idle_lock_time": 15, "max_session_time": 0, "reauth_on_exit": false] as [String: Any]
        var data: [String: Any]
        switch url.path {
        case "/core/auth/oauth2-provider/.well-known/oauth-authorization-server":
            precondition(auth == nil)
            data = ["client_id": "fixture", "client_login_policy": policy,
                    "code_challenge_methods_supported": ["S256"], "token_endpoint": "http://unsafe.invalid/"]
        case "/core/auth/oauth2-provider/token":
            precondition(auth == nil && request.httpMethod == "POST")
            data = ["access_token": "test-only", "expires_in": 120, "client_login_session_receipt": "test-receipt",
                    "refresh_token": "test-refresh"]
        case "/api/v1/authentication/client-login-session/status":
            precondition(request.value(forHTTPHeaderField: "X-JMS-Client-Login-Session") == "test-receipt")
            precondition(auth == "Bearer test-only")
            data = ["client_login_policy": policy]
        case "/api/v1/users/profile":
            precondition(auth == "Bearer test-only" && request.value(forHTTPHeaderField: "X-JMS-ORG") == "test-org")
            data = ["id": "test"]
        case "/api/v1/authentication/client-login-session/revoke":
            precondition(auth == "Bearer test-only")
            data = [:]
        default:
            fatalError("Unexpected path")
        }
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil),
              let bytes = try? JSONSerialization.data(withJSONObject: data) else { fatalError() }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    @MainActor
    static func verify(origin: URL) async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [JumpOAuthFixture.self]
        let keychain = JumpServerKeychain(origin: "test-" + UUID().uuidString)
        defer { keychain.write(nil) }
        let auth = JumpServerOAuth(site: origin, configuration: config, storage: keychain)
        try await auth.login(authorize: { url in
            guard let params = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = params.first(where: { $0.name == "state" })?.value,
                  let callback = URL(string: "jms2://auth/callback?code=fixture&state=" + state) else { fatalError() }
            return callback
        }, expired: { fatalError("Unexpected expiration") })
        let (_, status) = try await auth.api("/api/v1/users/profile/", org: "test-org", body: nil)
        precondition(status == 200)
        let foreign = try? await auth.api("https://unsafe.invalid/api/v1/users/profile/", org: nil, body: nil)
        precondition(foreign == nil)
        guard let saved = keychain.read() else { fatalError("Missing stored token") }
        auth.logout(forget: false)
        let offline = URLSessionConfiguration.ephemeral
        offline.protocolClasses = [OfflineFixture.self]
        let disconnected = JumpServerOAuth(site: origin, configuration: offline, storage: keychain)
        do {
            _ = try await disconnected.restore { fatalError() }
            fatalError("An offline restore cannot be authenticated")
        } catch is URLError {
            disconnected.logout(forget: false)
        }
        precondition(keychain.read() == saved)
        let restarted = JumpServerOAuth(site: origin, configuration: config, storage: keychain)
        let restored = try await restarted.restore { fatalError() }
        precondition(restored)
        restarted.logout(forget: false)
        guard var snapshot = try JSONSerialization.jsonObject(with: saved) as? [String: Any] else { fatalError() }
        snapshot["expiry"] = Date.distantPast.timeIntervalSinceReferenceDate
        keychain.write(try JSONSerialization.data(withJSONObject: snapshot))
        let rotated = JumpServerOAuth(site: origin, configuration: config, storage: keychain)
        let fresh = try await rotated.restore { fatalError() }
        precondition(fresh)
        rotated.logout()
        precondition(keychain.read() == nil)
        snapshot["lastActivity"] = Date.distantPast.timeIntervalSinceReferenceDate
        keychain.write(try JSONSerialization.data(withJSONObject: snapshot))
        let timedOut = JumpServerOAuth(site: origin, configuration: config, storage: keychain)
        let permitted = try await timedOut.restore { fatalError() }
        precondition(!permitted && keychain.read() == nil)
        timedOut.logout()
        let afterLogout = try? await auth.api("/api/v1/users/profile/", org: nil, body: nil)
        precondition(afterLogout == nil)
    }
}
#endif

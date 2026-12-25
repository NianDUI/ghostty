#if XGHOSTTY
import AuthenticationServices
import CryptoKit

private final class JumpNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor
final class JumpServerOAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private struct Policy: Codable {
        let reauthOnExit: Bool
        let idleLockTime: Int
        let maxSessionTime: Int
    }
    private struct Discovery: Decodable {
        let clientId: String
        let codeChallengeMethodsSupported: [String]
        let clientLoginPolicy: Policy
    }
    private struct Token: Codable {
        var refreshToken: String?
        let accessToken: String
        let expiresIn: Int
        var clientLoginSessionReceipt: String?
        let clientLoginPolicy: Policy?
    }

    struct Attempt {
        static let callback = "jms2://auth/callback"
        let state: String
        let verifier: String
        let client: String

        init(client: String) {
            self.client = client
            state = Self.random()
            verifier = Self.random()
        }

        private static func base64(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }

        private static func random() -> String {
            SymmetricKey(size: .bits256).withUnsafeBytes { base64(Data($0)) }
        }

        func authorize(_ site: URL) -> URL {
            let digest = SHA256.hash(data: Data(verifier.utf8))
            let parameters = [
                "client_id": client, "response_type": "code", "state": state,
                "code_challenge": Self.base64(Data(digest)), "code_challenge_method": "S256",
                "redirect_uri": Self.callback, "scope": "write read", "client_login_policy_version": "1"
            ]
            return site.appendingPathComponent("core/auth/oauth2-provider/authorize/")
                .appending(queryItems: parameters.map { URLQueryItem(name: $0.key, value: $0.value) })
        }

        static func callbackItems(_ callback: URL) throws -> [URLQueryItem] {
            let rejected = JumpServerError(message: "网页授权未通过或回调无效，请重新登录。")
            guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false),
                  parts.scheme == "jms2", parts.host == "auth", ["/callback", "/callback/"].contains(parts.path),
                  parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else { throw rejected }
            var query = URLComponents()
            query.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "&amp;", with: "&")
            return query.queryItems ?? []
        }

        func exchange(_ callback: URL) throws -> Data {
            let rejected = JumpServerError(message: "网页授权未通过或回调无效，请重新登录。")
            let items = try Self.callbackItems(callback)
            let codes = items.filter { $0.name == "code" }
            guard !items.contains(where: { $0.name == "error" }),
                  items.filter({ $0.name == "state" }) == [URLQueryItem(name: "state", value: state)],
                  codes.count == 1, let code = codes.first?.value, !code.isEmpty else { throw rejected }
            let parameters = ["grant_type": "authorization_code", "code": code, "redirect_uri": Self.callback,
                              "client_id": client, "code_verifier": verifier]
            var form = URLComponents()
            form.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
            return Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        }
    }

    private enum LockState: String, Codable { case pending, confirmed }

    private struct SavedLogin: Codable {
        let token: Token
        let client: String
        let started, expiry: Date
        let lock: LockState?
    }

    private let storage: JumpLoginStorage
    private var clientID = ""
    private var mayPersist = false
    private var closed = false
    private var renewal: Task<Void, Error>?
    private(set) var saveFailed = false
    private let site: URL
    private let session: URLSession
    private weak var anchor: NSWindow?
    private var browser: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var token: Token?
    private var expiry = Date.distantPast
    private var sessionDeadline = Date.distantFuture
    private var idleSeconds: TimeInterval = 0
    private var started = Date()
    private var lock: LockState?
    private var sleepObserver: NSObjectProtocol?
    private var lockRequest: Task<Void, Error>?
    private var verifying = false
    private var revision = 0
    var locked: Bool { lock != nil }
    var onLock: (() -> Void)?
    var systemIdle: () -> TimeInterval = {
        let events: [CGEventType] = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                     .leftMouseDragged, .rightMouseDragged, .scrollWheel, .keyDown, .flagsChanged]
        return events.map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }.min() ?? 0
    }
    private var activeSince = Date()
    private var check: Task<Void, Never>?

    init(site: URL, configuration: URLSessionConfiguration = .ephemeral, storage: JumpLoginStorage? = nil) {
        self.storage = storage ?? JumpServerKeychain(origin: site.absoluteString)
        self.site = site
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: JumpNoRedirect(), delegateQueue: nil)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor ?? NSApp.keyWindow ?? NSWindow()
    }

    // Multiple sites can authorize concurrently. Never route a URL by window focus.
    private static var pendingLogins: [String: JumpServerOAuth] = [:]
    private var externalState: String?
    private var timeout: Task<Void, Never>?

    static var handlesCallback: Bool {
        guard let url = URL(string: Attempt.callback),
              let owner = NSWorkspace.shared.urlForApplication(toOpen: url) else { return false }
        return owner.resolvingSymlinksInPath().path == Bundle.main.bundleURL.resolvingSymlinksInPath().path
    }

    static func receive(_ url: URL) -> Bool {
        guard let items = try? Attempt.callbackItems(url) else { return false }
        let states = items.filter { $0.name == "state" }
        guard states.count == 1, let state = states.first?.value, let login = pendingLogins[state] else { return false }
        login.complete(.success(url))
        login.anchor?.makeKeyAndOrderFront(nil)
        return true
    }

    func openExternal(_ url: URL, open: (URL) -> Bool) async throws -> URL {
        try Task.checkCancellation()
        guard !closed, continuation == nil,
              let state = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "state" })?.value, !state.isEmpty,
              Self.pendingLogins[state] == nil else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { pending in
            continuation = pending
            externalState = state
            Self.pendingLogins[state] = self
            timeout = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
                self?.complete(.failure(JumpServerError(message: "网页授权超时，请重新打开授权页面。")))
            }
            if !open(url) { complete(.failure(JumpServerError(message: "无法打开默认浏览器，请使用系统授权。"))) }
        }
    }

    private func complete(_ result: Result<URL, Error>) {
        if let externalState { Self.pendingLogins.removeValue(forKey: externalState) }
        externalState = nil
        timeout?.cancel()
        timeout = nil
        let pending = continuation
        continuation = nil
        browser = nil
        pending?.resume(with: result)
    }

    private func authorize(_ url: URL, window: NSWindow) async throws -> URL {
        anchor = window
        return try await withCheckedThrowingContinuation { pending in
            continuation = pending
            let auth = ASWebAuthenticationSession(url: url, callbackURLScheme: "jms2") { [weak self] url, _ in
                Task { @MainActor in
                    if let url { self?.complete(.success(url)) } else { self?.complete(.failure(CancellationError())) }
                }
            }
            auth.presentationContextProvider = self
            browser = auth
            if !auth.start() { complete(.failure(JumpServerError(message: "系统浏览器无法打开授权页面。"))) }
        }
    }

    private func fetch<T: Decodable>(_ path: String, form: Data? = nil) async throws -> T {
        var request = URLRequest(url: site.appendingPathComponent(path))
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let form {
            request.httpMethod = "POST"
            request.httpBody = form
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        if let http = response as? HTTPURLResponse, http.statusCode >= 500 || http.statusCode == 429 {
            throw URLError(.resourceUnavailable)
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 400,
           let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           fields["error"] as? String == "invalid_grant" {
            throw JumpSessionExpired.loginRequired
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let result = try? decoder.decode(T.self, from: data) else {
            throw JumpServerError(message: "站点未返回有效的 OAuth 授权信息，请检查 JumpServer 客户端配置。")
        }
        return result
    }

    func login(window: NSWindow, external: Bool, expired: @escaping @MainActor () -> Void) async throws {
        anchor = window
        try await login(authorize: { url in
            guard external else { return try await self.authorize(url, window: window) }
            guard Self.handlesCallback else {
                throw JumpServerError(message: "授权链接的默认应用已变化，请重新选择登录方式。")
            }
            return try await self.openExternal(url) { NSWorkspace.shared.open($0) }
        }, expired: expired)
    }

    func login(authorize: (URL) async throws -> URL, expired: @escaping @MainActor () -> Void) async throws {
        let config: Discovery = try await fetch("core/auth/oauth2-provider/.well-known/oauth-authorization-server")
        guard !config.clientId.isEmpty, config.codeChallengeMethodsSupported.contains("S256") else {
            throw JumpServerError(message: "站点未启用客户端 PKCE 授权。")
        }
        let attempt = Attempt(client: config.clientId)
        let callback = try await authorize(attempt.authorize(site))
        try Task.checkCancellation()
        let issued: Token = try await fetch("core/auth/oauth2-provider/token/", form: attempt.exchange(callback))
        let policy = issued.clientLoginPolicy ?? config.clientLoginPolicy
        guard !issued.accessToken.isEmpty, issued.expiresIn > 0, policy.maxSessionTime >= 0, policy.idleLockTime >= 0 else {
            throw JumpServerError(message: "登录策略或令牌无效。")
        }
        guard !closed else { throw CancellationError() }
        activeSince = Date()
        token = issued
        clientID = config.clientId
        mayPersist = !policy.reauthOnExit
        if !mayPersist { storage.write(nil) }
        started = Date()
        expiry = started.addingTimeInterval(Double(issued.expiresIn))
        idleSeconds = Double(policy.idleLockTime) * 60
        try await activate(expired: expired)
    }

    func restore(expired: @escaping @MainActor () -> Void) async throws -> Bool {
        guard let data = storage.read(), let saved = try? JSONDecoder().decode(SavedLogin.self, from: data) else {
            return false
        }
        let config: Discovery = try await fetch("core/auth/oauth2-provider/.well-known/oauth-authorization-server")
        let policy = config.clientLoginPolicy
        guard !closed else { throw CancellationError() }
        guard !policy.reauthOnExit, config.clientId == saved.client, policy.idleLockTime >= 0,
              policy.maxSessionTime >= 0, saved.started <= Date(),
              policy.maxSessionTime == 0 || Date().timeIntervalSince(saved.started) < Double(policy.maxSessionTime) * 60
        else {
            storage.write(nil)
            return false
        }
        clientID = saved.client
        token = saved.token
        started = saved.started
        expiry = saved.expiry
        idleSeconds = Double(policy.idleLockTime) * 60
        lock = saved.lock
        activeSince = started
        if policy.maxSessionTime > 0 {
            sessionDeadline = started.addingTimeInterval(Double(policy.maxSessionTime) * 60)
        }
        mayPersist = true
        try await renewIfNeeded()
        try await activate(expired: expired)
        return true
    }

    private func persist() {
        guard !closed, mayPersist, let token else { return }
        let saved = SavedLogin(token: token, client: clientID, started: started, expiry: expiry, lock: lock)
        if let data = try? JSONEncoder().encode(saved) { saveFailed = !storage.write(data) }
    }

    private func renewIfNeeded() async throws {
        if let renewal { return try await renewal.value }
        guard sessionValid, expiry.timeIntervalSinceNow < 45, let old = token,
              let refresh = old.refreshToken, !refresh.isEmpty else { return }
        let task = Task { @MainActor in
            var params = ["grant_type": "refresh_token", "client_id": clientID, "refresh_token": refresh]
            params["client_login_session_receipt"] = old.clientLoginSessionReceipt
            var form = URLComponents()
            form.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
            let body = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
            var next: Token = try await fetch("core/auth/oauth2-provider/token/", form: body)
            guard !closed, !next.accessToken.isEmpty, next.expiresIn > 0 else { throw CancellationError() }
            if next.refreshToken == nil { next.refreshToken = refresh }
            if next.clientLoginSessionReceipt == nil { next.clientLoginSessionReceipt = old.clientLoginSessionReceipt }
            if next.clientLoginPolicy?.reauthOnExit == true { mayPersist = false; storage.write(nil) }
            token = next
            expiry = Date().addingTimeInterval(Double(next.expiresIn))
            // A rotated refresh token can be single-use, even if the next status check fails.
            persist()
        }
        renewal = task
        defer { renewal = nil }
        try await task.value
    }

    private func activate(expired: @escaping @MainActor () -> Void) async throws {
        try await validate()
        guard !closed else { throw CancellationError() }
        checkIdle()
        persist()
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.closed, self.idleSeconds > 0 else { return }
                self.enterLock(.pending)
            }
        }
        check = Task { @MainActor [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    guard let self, !self.closed else { return }
                    guard self.sessionValid else { expired(); return }
                    self.checkIdle()
                    if self.verifying { continue }
                    if self.lock == .pending { try await self.syncLock() }
                    ticks += 1
                    let refreshing = self.expiry.timeIntervalSinceNow < 45 && self.token?.refreshToken != nil
                    if refreshing { try await self.renewIfNeeded() }
                    guard self.valid else { expired(); return }
                    if ticks.isMultiple(of: 12) || refreshing {
                        try await self.validate()
                    }
                } catch JumpSessionExpired.loginRequired {
                    if !Task.isCancelled { expired() }
                    return
                } catch {
                    // A failed heartbeat must not revoke a still-valid client login.
                    if Task.isCancelled { return }
                    continue
                }
            }
        }
    }

    private var sessionValid: Bool {
        !closed && Date() < sessionDeadline
    }

    private var valid: Bool { token != nil && sessionValid && Date() < expiry }

    private func checkIdle() {
        guard !closed, !locked, idleSeconds > 0, Date().timeIntervalSince(activeSince) >= idleSeconds,
              systemIdle() >= idleSeconds else { return }
        enterLock(.pending)
    }

    private func enterLock(_ state: LockState) {
        if locked && (!verifying || state == .confirmed) { return }
        revision += 1
        lock = state
        persist()
        onLock?()
    }

    private struct LockResponse: Decodable {
        struct State: Decodable { let locked: Bool }
        let clientLoginSession: State?
        let lockVersion: String?
        let verified, hasPassword: Bool?
        let code: String?
        let attemptsRemaining: Int?
    }

    private func lockAPI(_ action: String, body: [String: Any]? = nil) async throws -> LockResponse {
        let path = "/api/v1/authentication/client-login-session/" + action + "/"
        let (data, status) = try await request(path, org: nil, body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let response = try? decoder.decode(LockResponse.self, from: data)
        if response?.code == "lock_password_attempts_exceeded" { throw JumpSessionExpired.loginRequired }
        if response?.code == "invalid_client_lock_password", let remaining = response?.attemptsRemaining {
            throw JumpServerError(message: "锁屏密码错误，还可尝试 \(remaining) 次。")
        }
        if response?.code == "invalid_client_lock_password" {
            throw JumpServerError(message: "锁屏密码错误。")
        }
        if status == 401 { throw JumpSessionExpired.loginRequired }
        guard (200...299).contains(status), let response else {
            throw JumpServerError(message: "无法确认锁定状态，请重试或重新登录。")
        }
        return response
    }

    private func syncLock() async throws {
        guard lock == .pending else { return }
        if let lockRequest { return try await lockRequest.value }
        let task = Task { @MainActor in
            let response = try await lockAPI("lock", body: [:])
            guard !closed, response.clientLoginSession?.locked == true else {
                throw JumpServerError(message: "站点未确认锁定，请重试。")
            }
            lock = .confirmed
            persist()
        }
        lockRequest = task
        defer { lockRequest = nil }
        try await task.value
    }

    func unlock(password: String) async throws {
        guard locked, !verifying, !password.isEmpty else { throw CancellationError() }
        verifying = true
        revision += 1
        defer { verifying = false }
        let versionAtStart = revision
        try await syncLock()
        let info = try await lockAPI("unlock")
        if info.hasPassword == false {
            throw JumpServerError(message: "请先在 JumpServer 个人设置中设置客户端锁屏密码。")
        }
        guard revision == versionAtStart, info.clientLoginSession?.locked == true, let version = info.lockVersion,
              version.range(of: "^[a-f0-9]{32}$", options: .regularExpression) != nil else {
            throw JumpServerError(message: "锁定状态已变化，请重新登录。")
        }
        let result = try await lockAPI("unlock", body: ["password": password, "lock_version": version])
        guard !closed, revision == versionAtStart, result.verified == true, result.clientLoginSession?.locked == false else {
            throw JumpServerError(message: "未能解锁，请重试。")
        }
        revision += 1
        activeSince = Date()
        lock = nil
        persist()
    }

    private func validate() async throws {
        struct Session: Decodable {
            struct State: Decodable {
                let locked: Bool?
                let serverTime, effectiveExpiresAt, expiresAt: String?
            }
            let clientLoginSession: State?
            let clientLoginPolicy: Policy
        }
        let version = revision
        let (data, status) = try await request("/api/v1/authentication/client-login-session/status/", org: nil, body: nil)
        guard version == revision else { throw CancellationError() }
        if status == 403 || status == 401 {
            let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = fields?["code"] as? String ?? ""
            if code == "client_locked" {
                enterLock(.confirmed)
                return
            }
            if status == 401 || ["not_authenticated", "authentication_failed", "client_session_expired"].contains(code) {
                throw JumpSessionExpired.loginRequired
            }
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard (200...299).contains(status),
              let statusInfo = try? decoder.decode(Session.self, from: data),
              statusInfo.clientLoginPolicy.idleLockTime >= 0, statusInfo.clientLoginPolicy.maxSessionTime >= 0 else {
            throw JumpServerError(message: "客户端登录已失效，请重新授权。")
        }
        if statusInfo.clientLoginSession?.locked == true { enterLock(.confirmed) }
        sessionDeadline = .distantFuture
        if let state = statusInfo.clientLoginSession, let end = state.effectiveExpiresAt ?? state.expiresAt,
           let server = state.serverTime {
            let formatter = ISO8601DateFormatter()
            func timestamp(_ value: String) -> Date? {
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let date = formatter.date(from: value) { return date }
                formatter.formatOptions = [.withInternetDateTime]
                return formatter.date(from: value)
            }
            if let endDate = timestamp(end), let now = timestamp(server) {
                sessionDeadline = Date().addingTimeInterval(endDate.timeIntervalSince(now))
            }
        }
        let policy = statusInfo.clientLoginPolicy
        if policy.reauthOnExit && mayPersist {
            mayPersist = false
            storage.write(nil)
        }
        idleSeconds = Double(policy.idleLockTime) * 60
        if policy.maxSessionTime > 0 {
            sessionDeadline = min(sessionDeadline, started.addingTimeInterval(Double(policy.maxSessionTime) * 60))
        }
        guard valid else { throw JumpSessionExpired.loginRequired }
    }

    func api(_ path: String, org: String?, body: [String: Any]?) async throws -> (Data, Int) {
        checkIdle()
        let version = revision
        guard !locked else { throw JumpServerError(message: "请先解锁 JumpServer。") }
        let result = try await request(path, org: org, body: body, expectedRevision: version)
        checkIdle()
        guard version == revision else { throw CancellationError() }
        if result.1 == 401 || result.1 == 403,
           let fields = try? JSONSerialization.jsonObject(with: result.0) as? [String: Any],
           fields["code"] as? String == "client_locked" {
            enterLock(.confirmed)
            throw JumpServerError(message: "请先解锁 JumpServer。")
        }
        return result
    }

    private func request(_ path: String, org: String?, body: [String: Any]?,
                         expectedRevision: Int? = nil) async throws -> (Data, Int) {
        if sessionValid && expiry <= Date() { try await renewIfNeeded() }
        if let expectedRevision, revision != expectedRevision { throw CancellationError() }
        guard valid else { throw JumpSessionExpired.loginRequired }
        guard let token, path.hasPrefix("/api/v1/"),
              let url = URL(string: path, relativeTo: site)?.absoluteURL,
              url.scheme == "https", url.host == site.host, url.port == site.port else {
            throw JumpServerError(message: "请重新登录 JumpServer。")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(token.clientLoginSessionReceipt, forHTTPHeaderField: "X-JMS-Client-Login-Session")
        request.setValue(org, forHTTPHeaderField: "X-JMS-ORG")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(site.absoluteString, forHTTPHeaderField: "Referer")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard valid else { throw CancellationError() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 500 || status == 429 { throw URLError(.resourceUnavailable) }
        return (data, status)
    }

    func logout(forget: Bool = true) {
        guard !closed else { return }
        closed = true
        if forget { storage.write(nil) }
        renewal?.cancel()
        if let sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver) }
        sleepObserver = nil
        lockRequest?.cancel()
        onLock = nil
        check?.cancel()
        browser?.cancel()
        complete(.failure(CancellationError()))
        if forget, let token {
            var request = URLRequest(url: site.appendingPathComponent("api/v1/authentication/client-login-session/revoke/"))
            request.httpMethod = "POST"
            request.setValue("Bearer " + token.accessToken, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(#"{"reason":"logout"}"#.utf8)
            request.timeoutInterval = 3
            session.dataTask(with: request).resume()
        }
        token = nil
        session.finishTasksAndInvalidate()
    }
}
#endif

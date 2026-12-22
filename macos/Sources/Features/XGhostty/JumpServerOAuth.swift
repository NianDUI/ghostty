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

    private struct SavedLogin: Codable {
        let token: Token
        let client: String
        let started, expiry, lastActivity: Date
    }

    private let storage: JumpLoginStorage
    private var clientID = ""
    private var mayPersist = false
    private var lastSaved = Date.distantPast
    private var closed = false
    private var renewal: Task<Void, Error>?
    private var terminateObserver: NSObjectProtocol?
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
    private var lastActivity = Date()
    private var monitor: Any?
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
        token = issued
        clientID = config.clientId
        mayPersist = !policy.reauthOnExit
        if !mayPersist { storage.write(nil) }
        lastActivity = Date()
        started = lastActivity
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
              policy.maxSessionTime >= 0, saved.started <= Date(), saved.lastActivity <= Date(),
              policy.idleLockTime == 0 || Date().timeIntervalSince(saved.lastActivity) < Double(policy.idleLockTime) * 60,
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
        lastActivity = saved.lastActivity
        mayPersist = true
        try await renewIfNeeded()
        try await activate(expired: expired)
        return true
    }

    private func persist() {
        guard !closed, mayPersist, let token else { return }
        let saved = SavedLogin(token: token, client: clientID, started: started, expiry: expiry, lastActivity: lastActivity)
        if let data = try? JSONEncoder().encode(saved) { saveFailed = !storage.write(data) }
        lastSaved = Date()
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
        }
        renewal = task
        defer { renewal = nil }
        try await task.value
    }

    private func activate(expired: @escaping @MainActor () -> Void) async throws {
        try await validate()
        guard !closed else { throw CancellationError() }
        lastActivity = Date()
        persist()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.persist() }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .scrollWheel]) { [weak self] event in
            if let self, self.valid { self.lastActivity = Date() }
            return event
        }
        check = Task { @MainActor [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    guard let self, self.valid else { expired(); return }
                    ticks += 1
                    let refreshing = self.expiry.timeIntervalSinceNow < 45 && self.token?.refreshToken != nil
                    if refreshing { try await self.renewIfNeeded() }
                    if ticks.isMultiple(of: 12) || refreshing {
                        try await self.validate()
                        if refreshing || self.lastActivity > self.lastSaved { self.persist() }
                    }
                } catch is URLError {
                    // A failed heartbeat must not revoke a still-valid client login.
                    if Task.isCancelled { return }
                    continue
                } catch {
                    if !Task.isCancelled { expired() }
                    return
                }
            }
        }
    }

    private var sessionValid: Bool {
        !closed && Date() < sessionDeadline && (idleSeconds == 0 || Date().timeIntervalSince(lastActivity) < idleSeconds)
    }

    private var valid: Bool { token != nil && sessionValid && Date() < expiry }

    private func validate() async throws {
        struct Session: Decodable {
            struct State: Decodable {
                let locked: Bool?
                let serverTime, effectiveExpiresAt, expiresAt: String?
            }
            let clientLoginSession: State?
            let clientLoginPolicy: Policy
        }
        let (data, status) = try await api("/api/v1/authentication/client-login-session/status/", org: nil, body: nil)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if status >= 500 || status == 429 { throw URLError(.resourceUnavailable) }
        guard (200...299).contains(status),
              let statusInfo = try? decoder.decode(Session.self, from: data),
              statusInfo.clientLoginSession?.locked != true,
              statusInfo.clientLoginPolicy.idleLockTime >= 0, statusInfo.clientLoginPolicy.maxSessionTime >= 0 else {
            throw JumpServerError(message: "客户端登录已失效，请重新授权。")
        }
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
        guard valid else { throw JumpServerError(message: "登录已超时，请重新授权。") }
    }

    func api(_ path: String, org: String?, body: [String: Any]?) async throws -> (Data, Int) {
        if sessionValid && expiry <= Date() { try await renewIfNeeded() }
        guard valid, let token, path.hasPrefix("/api/v1/"),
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
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func logout(forget: Bool = true) {
        guard !closed else { return }
        closed = true
        if forget { storage.write(nil) }
        if let terminateObserver { NotificationCenter.default.removeObserver(terminateObserver) }
        terminateObserver = nil
        renewal?.cancel()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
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

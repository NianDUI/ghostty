#if XGHOSTTY
import SwiftUI
import WebKit

enum JumpSessionExpired: Error { case loginRequired }

struct JumpServerError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct JumpServerTicket: Decodable {
    struct Endpoint: Decodable {
        let host: String
        let port: Int

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Keys.self)
            host = try fields.decode(String.self, forKey: .host)
            if let number = try? fields.decode(Int.self, forKey: .port) {
                port = number
            } else {
                port = Int(try fields.decode(String.self, forKey: .port)) ?? 0
            }
        }
        private enum Keys: CodingKey { case host, port }
    }

    struct Token: Decodable {
        let id: String
        let value: String
    }

    var allowsTransfer = false
    let endpoint: Endpoint
    private enum CodingKeys: String, CodingKey { case endpoint, token, `protocol` }
    let token: Token
    let `protocol`: String

    // Treat the client URL as data only. Never run a server-supplied command.
    static func parse(_ url: String, id: String) throws -> Self {
        guard url.hasPrefix("jms2://"),
              let encoded = url.dropFirst(7).removingPercentEncoding,
              let data = Data(base64Encoded: encoded),
              let ticket = try? JSONDecoder().decode(Self.self, from: data),
              ticket.protocol == "ssh", ticket.token.id == id,
              id.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
              !ticket.token.value.isEmpty,
              !ticket.token.value.contains(where: { $0.isNewline }),
              (1...65535).contains(ticket.endpoint.port),
              ticket.endpoint.host.range(of: #"^[a-zA-Z0-9:][a-zA-Z0-9.:-]*\z"#, options: .regularExpression) != nil
        else { throw JumpServerError(message: "SSH 连接信息无效，请检查 Koko 网关配置。") }
        return ticket
    }
}

@MainActor
final class JumpServerClient {
    struct Asset: Decodable, Identifiable, Hashable {
        let id, name, address: String
        let orgId: String?
        let isActive: Bool?
    }

    struct Account: Decodable, Identifiable {
        let id: String?
        let username, alias, name: String?
    }

    struct Page: Decodable {
        let results: [Asset]
        let count: Int
    }

    let browser: WKWebView
    let oauth: JumpServerOAuth?
    let site: URL
    private let assetsPath = "/api/v1/perms/users/self/assets/"
    private let tokenPath = "/api/v1/authentication/connection-token/"

    init(address: String, systemBrowser: Bool = false) throws {
        guard let parts = URLComponents(string: address), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path),
              let url = parts.url else {
            throw JumpServerError(message: "请输入 HTTPS 站点根地址，例如 https://jms.example.com")
        }
        site = url
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        browser = WKWebView(frame: .zero, configuration: config)
        oauth = systemBrowser ? JumpServerOAuth(site: url) : nil
        if !systemBrowser { browser.load(URLRequest(url: url.appendingPathComponent("luna/"))) }
    }

    // Keep session cookies in WebKit. Isolate fetch from scripts on the login page.
    private func request<T: Decodable>(_ path: String, org: String? = nil, body: [String: Any]? = nil) async throws -> T {
        if let oauth {
            let (data, status) = try await oauth.api(path, org: org, body: body)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            if status == 401 { throw JumpSessionExpired.loginRequired }
            let payload = data.isEmpty ? Data("{}".utf8) : data
            if (200...299).contains(status), let result = try? decoder.decode(T.self, from: payload) {
                return result
            }
            if path == tokenPath + "?acl_stepwise=true", let pending = try? decoder.decode(Grant.self, from: data),
               pending.isActive == false, pending.acl != nil, let result = pending as? T {
                return result
            }
            throw JumpServerError(message: "请求失败（HTTP \(status)），请检查登录状态、授权和站点版本。")
        }
        let script = """
        if (location.origin !== new URL(site).origin) return '401';
        const cookies = new Map(document.cookie.split('; ').map(pair => {
            const i = pair.indexOf('=');
            return [pair.slice(0,i), decodeURIComponent(pair.slice(i+1)).replace(/^["']|["']$/g, '')];
        }));
        const headers = {Accept:'application/json'};
        const organization = org || cookies.get('X-JMS-LUNA-ORG') || cookies.get('X-JMS-ORG');
        if (organization) headers['X-JMS-ORG'] = organization;
        if (body) {
            headers['Content-Type'] = 'application/json';
            for (const prefix of [cookies.get('SESSION_COOKIE_NAME_PREFIX') || '', 'jms_', '']) {
                const csrf = cookies.get(prefix+'csrftoken') || cookies.get(prefix+'csrf_token');
                if (csrf) { headers['X-CSRFToken'] = csrf; break; }
            }
        }
        const response = await fetch(new URL(path, site), {
            method: body ? 'POST' : 'GET', headers, mode:'same-origin', redirect:'error',
            cache:'no-store', body:body ? JSON.stringify(body) : undefined,
            signal:AbortSignal.timeout(30000)
        });
        if (response.ok) return (await response.text()) || '{}';
        if (body && path.endsWith('connection-token/?acl_stepwise=true')) {
            const pending = await response.json().catch(() => null);
            if (pending?.id && pending.acl && pending.is_active === false) return JSON.stringify(pending);
        }
        return String(response.status);
        """
        let args: [String: Any] = ["site": site.absoluteString, "path": path, "org": org ?? "",
                                   "body": (body as Any?) ?? NSNull()]
        let result = try await browser.callAsyncJavaScript(script, arguments: args, in: nil, contentWorld: .defaultClient)
        try Task.checkCancellation()
        let text = result as? String ?? ""
        if text == "401" { throw JumpSessionExpired.loginRequired }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let value = try? decoder.decode(T.self, from: Data(text.utf8)) else {
            let status = Int(text).map { "（HTTP \($0)）" } ?? ""
            throw JumpServerError(message: "请求失败\(status)，请检查登录状态、授权和站点版本。")
        }
        return value
    }

    struct Profile: Decodable { let id: String; let username: String? }
    struct Organization: Decodable, Identifiable { let id, name: String }

    func currentOrganization() async throws -> Organization {
        try await request("/api/v1/orgs/orgs/current/")
    }

    func organizations() async throws -> [Organization] {
        struct Permissions: Decodable { let workbenchOrgs: [Organization]? }
        let result: Permissions = try await request("/api/v1/users/profile/permissions/")
        return result.workbenchOrgs ?? []
    }

    func profile() async throws -> Profile {
        let profile: Profile = try await request("/api/v1/users/profile/?fields_size=mini")
        guard !profile.id.isEmpty else { throw JumpServerError(message: "请先完成登录。") }
        return profile
    }

    func assets(search: String, offset: Int, org: String? = nil) async throws -> Page {
        var query = URLComponents()
        query.queryItems = [URLQueryItem(name: "search", value: search)]
        let fields = "id,name,address,org_id,is_active"
        return try await request("\(assetsPath)?fields=\(fields)&order=name&limit=50&offset=\(offset)&\(query.percentEncodedQuery ?? "")", org: org)
    }

    func detail(_ asset: Asset) async throws -> (Asset, [Account]) {
        struct Detail: Decodable {
            struct Service: Decodable { let name: String }
            let id, name, address, orgId: String?
            let isActive: Bool?
            let permedAccounts: [Account]
            let permedProtocols: [Service]?
        }
        guard UUID(uuidString: asset.id) != nil else { throw JumpServerError(message: "资产 ID 无效") }
        let detail: Detail = try await request(assetsPath + asset.id + "/", org: asset.orgId)
        if detail.permedProtocols?.contains(where: { $0.name == "ssh" }) == false {
            throw JumpServerError(message: "该资产未授权 SSH 连接。")
        }
        guard detail.id == asset.id, detail.isActive != false,
              asset.orgId == nil || detail.orgId == nil || asset.orgId == detail.orgId else {
            throw JumpServerError(message: "资产已停用或归属已变化，请刷新授权列表。")
        }
        let current = Asset(id: asset.id, name: detail.name ?? asset.name, address: detail.address ?? asset.address,
                            orgId: detail.orgId ?? asset.orgId, isActive: detail.isActive)
        let accounts = detail.permedAccounts.filter { !($0.id ?? "").isEmpty && $0.alias?.hasPrefix("@") == false }
        return (current, accounts)
    }

    struct Method: Decodable {
        let value: String
        let label: String?
        let challengeRequired: Bool?
    }

    enum Challenge {
        case reason
        case method([Method])
        case code(Method)
        case review
        case waiting
    }

    typealias Prompt = @MainActor (Challenge) -> String?
    private struct Grant: Decodable {
        struct ACL: Decodable {
            let requirements: [String: String]
            let cancelled: Bool?
            let faceOnline: Bool?
            let reviewStatus, error: String?
            let mfaMethods: [Method]?
        }
        let id: String
        struct Action: Decodable {
            let value: String
            init(from decoder: Decoder) throws {
                struct Choice: Decodable { let value: String }
                let field = try decoder.singleValueContainer()
                if let raw = try? field.decode(String.self) { value = raw } else { value = try field.decode(Choice.self).value }
            }
        }
        let actions: [Action]?
        let acl: ACL?
        let isActive, isExpired, accountPreparationRequired: Bool?
    }

    private func authorize(_ grant: Grant, org: String?, prompt: Prompt?) async throws -> Grant {
        var current = grant
        let path = tokenPath + grant.id + "/acl/"
        var waiting = false
        do {
            while let acl = current.acl {
                try Task.checkCancellation()
                guard !["rejected", "closed"].contains(acl.reviewStatus ?? ""),
                      acl.cancelled != true, acl.error?.isEmpty != false,
                      !acl.requirements.values.contains("failed") else {
                    throw JumpServerError(message: "连接申请已拒绝、关闭或验证失败。")
                }
                let pending = acl.requirements.filter { $0.value != "passed" }
                if pending.isEmpty { break }
                guard let prompt, acl.faceOnline != true, pending["face"] == nil,
                      let step = ["reason", "mfa", "review"].first(where: { pending[$0] != nil }) else {
                    throw JumpServerError(message: "站点要求其他验证，请在 Luna 中完成连接。")
                }
                var payload: [String: Any] = ["step": step]
                switch step {
                case "reason":
                    guard let reason = prompt(.reason)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !reason.isEmpty, reason.count <= 4096 else { throw CancellationError() }
                    payload["reason"] = reason
                case "mfa":
                    guard let choices = acl.mfaMethods, !choices.isEmpty else {
                        throw JumpServerError(message: "无可用的 MFA 验证方式，请在 Luna 中完成连接。")
                    }
                    guard let choice = prompt(.method(choices)),
                          let method = choices.first(where: { $0.value == choice }) else { throw CancellationError() }
                    payload["mfa_type"] = choice
                    if method.challengeRequired == true {
                        let send: [String: Any] = ["step": step, "mfa_type": choice, "mfa_send": true]
                        let _: Acknowledgement = try await request(path, org: org, body: send)
                    }
                    guard let code = prompt(.code(method)), !code.isEmpty else { throw CancellationError() }
                    payload["mfa_code"] = code
                default:
                    if waiting {
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                        guard prompt(.waiting) != nil else { throw CancellationError() }
                    } else {
                        guard prompt(.review) != nil else { throw CancellationError() }
                        waiting = true
                    }
                }
                let next: Grant = try await request(path, org: org, body: payload)
                guard next.id == grant.id, next.isExpired != true else {
                    throw JumpServerError(message: "审批令牌已失效，请重新连接。")
                }
                current = next
                if waiting, prompt(.waiting) == nil { throw CancellationError() }
                if step != "review", let status = next.acl?.requirements[step], status != "passed" {
                    throw JumpServerError(message: "验证未通过，请重新连接。")
                }
            }
            return current
        } catch {
            if current.isActive == false && current.acl?.cancelled != true {
                let _: Acknowledgement? = try? await request(path, org: org, body: ["cancel": true])
            }
            throw error
        }
    }

    private struct Acknowledgement: Decodable {}

    func ticket(_ asset: Asset, account: String, prompt: Prompt? = nil) async throws -> JumpServerTicket {
        struct ClientURL: Decodable { let url: String }
        let initial: Grant = try await request(tokenPath + "?acl_stepwise=true", org: asset.orgId, body: [
            "protocol": "ssh", "asset": asset.id, "account": account,
            "connect_method": "ssh_client", "connect_options": ["token_reusable": false]
        ])
        guard UUID(uuidString: initial.id) != nil else { throw JumpServerError(message: "连接令牌无效") }
        let grant = try await authorize(initial, org: asset.orgId, prompt: prompt)
        guard grant.isActive == true, grant.isExpired != true, grant.accountPreparationRequired != true,
              grant.acl?.cancelled != true, grant.acl?.faceOnline != true,
              grant.acl?.requirements.values.allSatisfy({ $0 == "passed" }) != false else {
            throw JumpServerError(message: "令牌未就绪或需要额外验证，请在 Luna 中完成连接。")
        }
        let response: ClientURL = try await request(tokenPath + grant.id + "/client-url/", org: asset.orgId)
        var ticket = try JumpServerTicket.parse(response.url, id: grant.id)
        // The terminal wrapper supports both directions. Never enable it for partial grants.
        let actions = Set(grant.actions?.map(\.value) ?? [])
        ticket.allowsTransfer = actions.isSuperset(of: ["upload", "download"])
        return ticket
    }
}

extension JumpServerClient {
    struct Branch {
        struct Folder: Identifiable {
            let id, name: String
        }
        var folders: [Folder] = []
        var assetIDs: [String] = []
    }

    private struct TreePage: Decodable {
        struct Row: Decodable {
            struct Meta: Decodable {
                struct Item: Decodable { let id: String? }
                let type: String?
                let data: Item?
            }
            let id, key, name, title: String?
            let isParent: Bool?
            let meta: Meta?
        }
        struct Pagination: Decodable {
            let hasMore: Bool?
            let next: String?
            let nextOffset: Int?
        }
        let results: [Row]
        let nodePagination, assetPagination: Pagination?

        private enum Keys: CodingKey { case results, nodePagination, assetPagination }
        init(from decoder: Decoder) throws {
            if let rows = try? decoder.singleValueContainer().decode([Row].self) {
                results = rows
                nodePagination = nil
                assetPagination = nil
            } else {
                let fields = try decoder.container(keyedBy: Keys.self)
                results = try fields.decode([Row].self, forKey: .results)
                nodePagination = try fields.decodeIfPresent(Pagination.self, forKey: .nodePagination)
                assetPagination = try fields.decodeIfPresent(Pagination.self, forKey: .assetPagination)
            }
        }
    }

    func branch(parent: String, org: String?) async throws -> Branch {
        var result = Branch()
        var folders = Set<String>()
        var assets = Set<String>()
        let invalid = JumpServerError(message: "目录分页异常，请刷新。")
        for isAsset in [false, true] {
            if parent.isEmpty && isAsset { break }
            var params = isAsset
                ? ["include_nodes": "false", "include_assets": "true", "asset_page_size": "100"]
                : ["node_page_size": "100"]
            if !parent.isEmpty { params["parent_key"] = parent }
            var visited = Set<String>()
            while true {
                var url = URLComponents()
                url.path = "/api/v1/perms/users/self/nodes/children-with-assets/tree/"
                url.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
                guard let path = url.string?.replacingOccurrences(of: "+", with: "%2B"),
                      visited.insert(path).inserted else { throw invalid }
                let page: TreePage = try await request(path, org: org)
                for row in page.results {
                    guard let key = row.key ?? row.id, !key.isEmpty else { continue }
                    if row.meta?.type == "node" || row.isParent == true {
                        if folders.insert(key).inserted {
                            result.folders.append(.init(id: key, name: row.name ?? row.title ?? key))
                        }
                    } else {
                        let id = row.meta?.data?.id ?? key
                        if assets.insert(id).inserted { result.assetIDs.append(id) }
                    }
                }
                guard let paging = isAsset ? page.assetPagination : page.nodePagination,
                      paging.hasMore == true else { break }
                if isAsset {
                    guard let next = paging.nextOffset, next > (Int(params["asset_offset"] ?? "") ?? 0) else { throw invalid }
                    params["asset_offset"] = String(next)
                } else {
                    guard let next = paging.next, let cursor = URLComponents(string: next)?.queryItems?
                        .first(where: { $0.name == "node_cursor" })?.value else { throw invalid }
                    params["node_cursor"] = cursor
                }
            }
        }
        return result
    }

    func inventory(org: String?) async throws -> [Asset] {
        var assets: [Asset] = []
        var seen = Set<String>()
        var offset = 0
        while true {
            let page = try await self.assets(search: "", offset: offset, org: org)
            let fresh = page.results.filter { seen.insert($0.id).inserted }
            assets.append(contentsOf: fresh)
            offset += page.results.count
            if offset >= page.count { return assets }
            if fresh.isEmpty { throw JumpServerError(message: "资产列表分页异常，请刷新。") }
        }
    }
}
#endif

#if XGHOSTTY
import Network
import SwiftUI

enum JumpAccountMode { case automatic, temporary, remember }

// Only stable identifiers can enter a workspace. Never persist tickets or client URLs.
struct JumpTarget: Codable, Hashable {
    let site, user: String
    let org: String?
    let asset: String

    var preferenceKey: String {
        let parts = [site, user, org ?? "", asset]
        return "xghostty.jumpServer.account." + parts.map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    }
}

struct JumpReference: Codable, Equatable {
    let target: JumpTarget
    let account: String
    let service: String
}

/// One choice per explicit tree operation. Account UUIDs belong to individual assets.
final class JumpBatchAccount {
    typealias Account = JumpServerClient.Account
    private var choice: Account?
    private(set) var cancelled = false

    func select(_ accounts: [Account], prompt: () -> String?) throws -> String {
        guard !cancelled else { throw CancellationError() }
        guard let choice else {
            guard let id = prompt(), let account = accounts.first(where: { $0.id == id }) else {
                cancelled = true
                throw CancellationError()
            }
            self.choice = account
            return id
        }
        let matches = accounts.filter { candidate in
            if let username = choice.username, !username.isEmpty { return candidate.username == username }
            guard let alias = choice.alias, !alias.isEmpty else { return false }
            return candidate.username?.isEmpty != false && candidate.alias == alias
        }
        let unique = matches.count == 1 ? matches : matches.filter {
            $0.name == choice.name && $0.alias == choice.alias
        }
        guard unique.count == 1, let id = unique.first?.id else {
            let reason = matches.isEmpty ? "未授权所选账号" : "同名账号无法唯一匹配"
            throw JumpServerError(message: "\(reason)，已跳过。")
        }
        return id
    }
}

struct JumpConnection {
    let reference: JumpReference
    let title, address, scope: String
    let ticket: JumpServerTicket
    let transferEnabled: Bool
    let logEnabled: Bool
    let loginCommands: [String]

    var summary: String { "\(scope) · \(title) · \(address)" }

    let readyMarker = "XGhostty-JMS-connected-" + UUID().uuidString

    struct Launch {
        let command: String
        let wrapped: Bool
        let fallback: Bool
        let status: String
    }

    /// Remote data supplies only validated endpoint fields. Local preferences cannot override the token grant.
    func launch(trzszPath: String?, trzsz: Bool, zmodem: Bool) -> Launch {
        let ssh = "/usr/bin/ssh -F /dev/null -o StrictHostKeyChecking=accept-new " +
            "-o PermitLocalCommand=yes -o 'LocalCommand=echo \(readyMarker)' " +
            "-o PreferredAuthentications=password -o NumberOfPasswordPrompts=1 " +
            "-p \(ticket.endpoint.port) -l JMS-\(ticket.token.id) -- \(ticket.endpoint.host)"
        guard ticket.allowsTransfer else {
            return Launch(command: ssh, wrapped: false, fallback: false,
                          status: "文件传输未启用：本次连接未同时获得上传和下载授权。")
        }
        guard transferEnabled else {
            return Launch(command: ssh, wrapped: false, fallback: false,
                          status: "文件传输未启用：在 JumpServer 站点设置中开启「允许终端文件传输」后重新连接。")
        }
        if let path = trzszPath, trzsz || zmodem {
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return Launch(command: quoted + " -d " + ssh, wrapped: true, fallback: true,
                          status: "文件传输：trzsz，rz/sz 使用内置文件选择框")
        }
        if zmodem {
            return Launch(command: ssh, wrapped: false, fallback: true,
                          status: "文件传输：ZMODEM 兜底（需本机安装 rz/sz）")
        }
        let reason = trzsz ? "本机未找到 trzsz" : "控制台文件传输开关已关闭"
        return Launch(command: ssh, wrapped: false, fallback: false,
                      status: "文件传输未启用：" + reason + "。")
    }
}

@MainActor
final class JumpSite: ObservableObject, Identifiable {
    typealias Asset = JumpServerClient.Asset
    let rowID = UUID()
    let id: String
    @Published private(set) var client: JumpServerClient?
    @Published private(set) var profile: JumpServerClient.Profile?
    @Published private(set) var organizations: [JumpServerClient.Organization] = []
    @Published private(set) var org: String?
    @Published private(set) var inventory: [Asset] = []
    @Published private(set) var branches: [String: JumpServerClient.Branch] = [:]
    @Published private(set) var busy = false
    struct Disclosure: Codable {
        var shown = false
        var allAssets = false
        var expanded = Set<String>()
    }
    @Published private(set) var disclosure = Disclosure()
    @Published var message = ""
    @Published var transferEnabled: Bool {
        didSet { defaults.set(transferEnabled, forKey: "jms.transfer." + id) }
    }
    @Published var showIP: Bool {
        didSet { defaults.set(showIP, forKey: "jms.showIP." + id) }
    }
    @Published var logEnabled: Bool {
        didSet { defaults.set(logEnabled, forKey: "jms.log." + id) }
    }
    private let defaults: UserDefaults
    private(set) var generation = UUID()
    private var byID: [String: Asset] = [:]
    private var loading = Set<String>()

    init(id: String, defaults: UserDefaults = .standard) {
        self.id = id
        self.defaults = defaults
        transferEnabled = defaults.bool(forKey: "jms.transfer." + id)
        showIP = defaults.bool(forKey: "jms.showIP." + id)
        logEnabled = defaults.bool(forKey: "jms.log." + id)
    }

    var label: String { String(id.dropFirst("https://".count)) }
    var username: String { profile?.username ?? profile?.id ?? "" }
    func asset(_ id: String) -> Asset? { byID[id] }
    func target(_ asset: Asset) -> JumpTarget {
        JumpTarget(site: id, user: profile?.id ?? "", org: asset.orgId ?? org, asset: asset.id)
    }

    private var restoration: Task<Void, Never>?
    private var triedRestore = false
    @Published private(set) var restoring = false
    @Published private(set) var canRetryRestore = false
    private var retry: Task<Void, Never>?
    @Published private(set) var locked = false
    var signingIn: Bool { client != nil && profile == nil && !locked }

    private func observeLock(_ oauth: JumpServerOAuth) {
        oauth.onLock = { [weak self, weak oauth] in
            guard let self, let oauth, self.client?.oauth === oauth else { return }
            self.clearTree()
            self.profile = nil
            self.organizations = []
            self.org = nil
            self.locked = true
            self.message = "站点已锁定，请使用客户端锁屏密码解锁。"
        }
        if oauth.locked { oauth.onLock?() }
    }

    func unlock(password: String) async throws {
        guard let client, let oauth = client.oauth, locked else { throw CancellationError() }
        do {
            try await oauth.unlock(password: password)
            guard self.client === client else { throw CancellationError() }
            locked = false
            message = ""
            try await authenticate()
        } catch {
            guard self.client === client else { throw CancellationError() }
            if error is JumpSessionExpired {
                expirationHandler(oauth)()
            } else if !oauth.locked {
                oauth.logout(forget: false)
                self.client = nil
                scheduleRetry()
            }
            throw error
        }
    }

    private func scheduleRetry() {
        canRetryRestore = true
        message = "暂时无法连接站点，将自动重试恢复登录。"
        retry?.cancel()
        retry = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 30_000_000_000) } catch { return }
            await self?.retryRestore()
        }
    }

    func retryRestore() async {
        guard canRetryRestore, !restoring else { return }
        triedRestore = false
        await resume()
    }

    func resume() async {
        if let restoration { return await restoration.value }
        guard !triedRestore, client == nil else { return }
        triedRestore = true
        restoring = true
        canRetryRestore = false
        message = ""
        let task = Task { @MainActor in
            guard let candidate = try? JumpServerClient(address: id, systemBrowser: true),
                  let oauth = candidate.oauth else { return }
            do {
                let resumed = try await oauth.restore(expired: expirationHandler(oauth))
                guard resumed, !Task.isCancelled, self.client == nil else {
                    oauth.logout(forget: false)
                    return
                }
                self.client = candidate
                observeLock(oauth)
                if !locked { try await authenticate() }
            } catch {
                if self.client === candidate && oauth.locked { return }
                if self.client === candidate { self.client = nil }
                oauth.logout(forget: !Task.isCancelled && error is JumpSessionExpired)
                guard !Task.isCancelled else { return }
                if error is URLError { scheduleRetry() } else { message = "无法恢复登录，请重新授权。" }
            }
        }
        restoration = task
        await task.value
        restoring = false
        restoration = nil
    }

    func expirationHandler(_ oauth: JumpServerOAuth) -> @MainActor () -> Void {
        { [weak self, weak oauth] in
            guard let self, let oauth, self.client?.oauth === oauth else { return }
            self.logout()
            self.message = "登录已过期，请重新授权。"
        }
    }

    func beginLogin(systemBrowser: Bool = false, replacing: JumpServerClient? = nil) throws {
        guard !restoring, !signingIn || client === replacing else {
            throw JumpServerError(message: "此站点正在登录，请在原窗口完成授权。")
        }
        canRetryRestore = false
        triedRestore = true
        logout()
        client = try JumpServerClient(address: id, systemBrowser: systemBrowser)
        if let oauth = client?.oauth { observeLock(oauth) }
    }

    private func clearTree() {
        generation = UUID()
        branches = [:]
        inventory = []
        byID = [:]
        disclosure = Disclosure()
        orders = [:]
        loading = []
        message = ""
        busy = false
    }

    private var orderKey: String { "jms.order." + id }
    @Published private var orders: [String: [String]] = [:]

    func ordered<Item: Identifiable>(_ items: [Item], in list: String) -> [Item] where Item.ID == String {
        guard let order = orders[list] else { return items }
        let ranks = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        return items.sorted { (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max) }
    }

    func move(_ source: String, relativeTo target: String, after: Bool, in list: String, ids: [String]) {
        guard let scope = disclosureScope, source != target, ids.contains(source) else { return }
        var updated = ids.filter { $0 != source }
        guard let index = updated.firstIndex(of: target) else { return }
        updated.insert(source, at: index + (after ? 1 : 0))
        guard updated != ids else { return }
        orders[list] = updated
        var saved = defaults.dictionary(forKey: orderKey) ?? [:]
        saved[scope] = orders
        defaults.set(saved, forKey: orderKey)
    }

    private var disclosureKey: String { "jms.disclosure." + id }

    private var disclosureScope: String? {
        guard let profile else { return nil }
        return [profile.id, org ?? ""].map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    }

    private func saveDisclosure() {
        guard let scope = disclosureScope, let data = try? JSONEncoder().encode(disclosure) else { return }
        var states = defaults.dictionary(forKey: disclosureKey) ?? [:]
        states[scope] = data
        defaults.set(states, forKey: disclosureKey)
    }

    private func restoreDisclosure() {
        guard let scope = disclosureScope,
              let data = defaults.dictionary(forKey: disclosureKey)?[scope] as? Data,
              let saved = try? JSONDecoder().decode(Disclosure.self, from: data) else { return }
        disclosure = saved
    }

    func forgetDisclosure() {
        defaults.removeObject(forKey: disclosureKey)
        defaults.removeObject(forKey: orderKey)
    }

    // The site is a disclosure container, not a remote asset folder.
    func setShown(_ shown: Bool) {
        disclosure.shown = shown
        saveDisclosure()
    }

    func collapseAll() {
        disclosure = Disclosure()
        saveDisclosure()
    }

    func toggleAllAssets() {
        disclosure.allAssets.toggle()
        saveDisclosure()
    }

    func logout() {
        retry?.cancel()
        canRetryRestore = false
        locked = false
        restoration?.cancel()
        clearTree()
        profile = nil
        organizations = []
        org = nil
        client?.oauth?.logout()
        client?.browser.stopLoading()
        client = nil
    }

    func authenticate() async throws {
        guard let client else { throw CancellationError() }
        let identity = try await client.profile()
        // A profile can be valid even when the org-list endpoint is forbidden.
        let choices = (try? await client.organizations()) ?? []
        let current = try? await client.currentOrganization()
        try Task.checkCancellation()
        guard self.client === client, !locked else { throw CancellationError() }
        organizations = choices
        let saved = defaults.string(forKey: "jms.org." + id + "." + identity.id)
        org = choices.first { $0.id == saved }?.id
            ?? choices.first { $0.id == current?.id }?.id
            ?? (choices.count == 1 ? choices.first?.id : nil)
        profile = identity
        await refresh()
        if client.oauth?.saveFailed == true { message = "钥匙串未保存登录，下次启动需重新授权。" }
    }

    func switchOrg(_ value: String?) async {
        guard let profile, value == nil || organizations.contains(where: { $0.id == value }) else { return }
        org = value
        defaults.set(value, forKey: "jms.org." + id + "." + profile.id)
        await refresh()
    }

    func refresh() async {
        clearTree()
        guard let client, let profile else { return }
        restoreDisclosure()
        if let scope = disclosureScope {
            orders = defaults.dictionary(forKey: orderKey)?[scope] as? [String: [String]] ?? [:]
        }
        let version = generation
        busy = true
        defer { if version == generation { busy = false } }
        do {
            let identity = try await client.profile()
            guard generation == version else { return }
            guard identity.id == profile.id else { throw JumpServerError(message: "登录身份已变化，请重新登录。") }
            let rows = try await client.inventory(org: org)
            guard generation == version else { return }
            byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            inventory = rows
            try await loadBranch("")
        } catch {
            if generation == version { message = JumpServerError.describe(error) }
        }
    }

    private func loadBranch(_ key: String) async throws {
        guard let client, branches[key] == nil else { return }
        let version = generation
        let branch = try await client.branch(parent: key, org: org)
        guard generation == version else { throw CancellationError() }
        branches[key] = branch
    }

    func toggle(_ key: String, collapseDescendants: Bool) {
        if disclosure.expanded.remove(key) == nil {
            disclosure.expanded.insert(key)
        } else if collapseDescendants {
            var pending = [key]
            var visited = Set<String>()
            while let parent = pending.popLast() {
                guard visited.insert(parent).inserted else { continue }
                for folder in branches[parent]?.folders ?? [] where !visited.contains(folder.id) {
                    disclosure.expanded.remove(folder.id)
                    pending.append(folder.id)
                }
            }
        }
        saveDisclosure()
    }

    func loadExpanded(_ key: String) async {
        guard disclosure.expanded.contains(key), branches[key] == nil, loading.insert(key).inserted else { return }
        let version = generation
        defer { if generation == version { loading.remove(key) } }
        do {
            try await loadBranch(key)
        } catch {
            guard generation == version, !Task.isCancelled else { return }
            message = JumpServerError.describe(error)
        }
    }

    private func loadFolders(_ key: String, recursive: Bool) async throws -> Set<String> {
        let version = generation
        var pending = [key]
        var visited = Set<String>()
        while let next = pending.popLast() {
            guard visited.insert(next).inserted else { continue }
            try Task.checkCancellation()
            try await loadBranch(next)
            guard generation == version, let branch = branches[next] else { throw CancellationError() }
            if recursive { pending += branch.folders.map(\.id) }
        }
        return visited
    }

    func expand(_ key: String, recursive: Bool) async throws {
        let version = generation
        let keys = try await loadFolders(key, recursive: recursive)
        guard version == generation, !Task.isCancelled else { throw CancellationError() }
        disclosure.expanded.formUnion(keys)
        saveDisclosure()
    }

    func group(_ key: String, recursive: Bool = true) async throws -> [Asset] {
        let version = generation
        let keys = try await loadFolders(key, recursive: recursive)
        guard version == generation, !Task.isCancelled else { throw CancellationError() }
        let found = Set(keys.flatMap { branches[$0]?.assetIDs ?? [] })
        return inventory.filter { found.contains($0.id) }
    }

    func displayName(_ asset: Asset) -> String {
        guard showIP, !asset.address.isEmpty, asset.address != asset.name else { return asset.name }
        return asset.address + "（" + asset.name + "）"
    }

    static func ipList(_ assets: [Asset]) -> String {
        assets.compactMap { asset -> String? in
            let address = asset.address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard IPv4Address(address) != nil || IPv6Address(address) != nil else { return nil }
            return address
        }.joined(separator: "\n")
    }

    // Keep commands out of workspace references and connection arguments. A temporary
    // account must never inherit commands written for the default account.
    struct CommandSettings {
        let target: JumpTarget
        let accounts: [JumpServerClient.Account]
        let preferred: String
        var drafts: [String: String]
    }

    private var commandsKey: String { "jms.loginCommands." + id }

    private func commandKey(_ target: JumpTarget, _ account: String) -> String {
        target.preferenceKey + "." + Data(account.utf8).base64EncodedString()
    }

    private func commands(_ target: JumpTarget, _ account: String) -> [String] {
        defaults.dictionary(forKey: commandsKey)?[commandKey(target, account)] as? [String] ?? []
    }

    func commandSettings(for asset: Asset) async throws -> CommandSettings {
        guard let client, let user = profile?.id else { throw JumpSessionExpired.loginRequired }
        let version = generation
        let identity = try await client.profile()
        guard identity.id == user, version == generation else { throw JumpSessionExpired.loginRequired }
        let (detail, accounts) = try await client.detail(asset)
        guard version == generation, self.client === client else { throw CancellationError() }
        let target = self.target(detail)
        let ids = accounts.compactMap(\.id)
        guard let first = ids.first else { throw JumpServerError(message: "没有可用的 SSH 账号。") }
        let preferred = defaults.string(forKey: target.preferenceKey).flatMap { ids.contains($0) ? $0 : nil }
        var drafts = [String: String]()
        for id in ids { drafts[id] = commands(target, id).joined(separator: "\n") }
        return CommandSettings(target: target, accounts: accounts, preferred: preferred ?? first, drafts: drafts)
    }

    func saveCommands(_ settings: CommandSettings, drafts: [String: String]) throws {
        guard settings.target.site == id, settings.target.user == profile?.id else {
            throw JumpServerError(message: "登录身份已变化，请重新打开设置。")
        }
        var stored = defaults.dictionary(forKey: commandsKey) ?? [:]
        for (id, original) in settings.drafts {
            guard let text = drafts[id], text != original else { continue }
            let lines = text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) else {
                throw JumpServerError(message: "命令不能包含制表符或其他控制字符。")
            }
            let key = commandKey(settings.target, id)
            if lines.isEmpty { stored.removeValue(forKey: key) } else { stored[key] = lines }
        }
        defaults.set(stored, forKey: commandsKey)
    }

    func forgetCommands() { defaults.removeObject(forKey: commandsKey) }

    func connect(_ target: JumpTarget, account: String?, choose: JumpAccountMode,
                 batch: JumpBatchAccount? = nil, prompt: JumpServerClient.Prompt? = nil,
                 picker: (Asset, [JumpServerClient.Account], String?) -> String?) async throws -> JumpConnection {
        guard let client, target.site == id, profile?.id == target.user else {
            throw JumpServerError(message: "请使用保存工作区时的账号登录 \(label)。")
        }
        let identity = try await client.profile()
        guard identity.id == target.user else { throw JumpServerError(message: "登录身份不匹配，请重新登录。") }
        let stub = Asset(id: target.asset, name: target.asset, address: "", orgId: target.org, isActive: nil)
        let (asset, accounts) = try await client.detail(stub)
        guard self.client === client else { throw CancellationError() }
        guard !accounts.isEmpty else { throw JumpServerError(message: "\(asset.name) 没有可用的托管账号。") }
        let resolved = JumpTarget(site: id, user: target.user, org: asset.orgId, asset: asset.id)
        let saved = account ?? defaults.string(forKey: resolved.preferenceKey)
        let matched = accounts.first { $0.id == saved }
        let selected: String?
        if let batch {
            selected = try batch.select(accounts) { picker(asset, accounts, saved) }
        } else if choose != .automatic || (saved != nil && matched == nil) || (matched == nil && accounts.count > 1) {
            selected = picker(asset, accounts, saved)
        } else {
            selected = (matched ?? accounts.first)?.id
        }
        guard let selected, let entry = accounts.first(where: { $0.id == selected }) else { throw CancellationError() }
        try Task.checkCancellation()
        let ticket = try await client.ticket(asset, account: selected, prompt: prompt)
        guard self.client === client else { throw CancellationError() }
        if choose == .remember || (choose == .automatic && account == nil) {
            defaults.set(selected, forKey: resolved.preferenceKey)
        }
        let orgName = organizations.first { $0.id == resolved.org }?.name ?? resolved.org ?? "当前组织"
        let scope = "\(label) / \(orgName) / \(username)"
        return JumpConnection(reference: JumpReference(target: resolved, account: selected, service: "ssh"),
                              title: "\(asset.name) · \(entry.username ?? entry.name ?? selected)",
                              address: asset.address, scope: scope, ticket: ticket,
                              transferEnabled: transferEnabled && ticket.allowsTransfer, logEnabled: logEnabled,
                              loginCommands: commands(resolved, selected))
    }
}

extension JumpServerError {
    static func describe(_ error: Error) -> String {
        if error is JumpSessionExpired { return "请先完成网页登录或重新授权。" }
        return (error as? JumpServerError)?.message ?? "请求未完成，请检查网络或重新登录。"
    }
}

@MainActor
final class JumpServerSession: ObservableObject {
    static let shared = JumpServerSession()
    @Published private(set) var sites: [JumpSite]
    private let defaults: UserDefaults
    private static let key = "xghostty.jumpServer.sites"
    private static let placementKey = "xghostty.jumpServer.belowLocal"
    private static let slotsKey = "xghostty.jumpServer.rootSlots"
    @Published private(set) var slots: [String: Int]

    private static let parentsKey = "xghostty.jumpServer.parentGroups"
    private var parents: [String: String]

    func parent(of site: JumpSite, groups: Set<UUID>) -> UUID? {
        guard let id = parents[site.id].flatMap(UUID.init(uuidString:)), groups.contains(id) else { return nil }
        return id
    }

    // Count only local siblings in the destination folder.
    func slot(_ site: JumpSite, roots: Int) -> Int {
        min(roots, max(0, slots[site.id] ?? 0))
    }

    func place(_ site: JumpSite, at index: Int, parent: UUID? = nil,
               relativeTo peer: JumpSite? = nil, after: Bool = false) {
        guard sites.contains(where: { $0 === site }), peer !== site else { return }
        var ordered = sites.filter { $0 !== site }
        if let peer, let i = ordered.firstIndex(where: { $0 === peer }) {
            ordered.insert(site, at: i + (after ? 1 : 0))
        } else if after {
            ordered.insert(site, at: 0)
        } else {
            ordered.append(site)
        }
        parents[site.id] = parent?.uuidString
        defaults.set(parents, forKey: Self.parentsKey)
        slots[site.id] = index
        sites = ordered
        defaults.set(slots, forKey: Self.slotsKey)
        defaults.set(sites.map(\.id), forKey: Self.key)
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        parents = defaults.dictionary(forKey: Self.parentsKey) as? [String: String] ?? [:]
        let legacy = Set(defaults.stringArray(forKey: Self.placementKey) ?? [])
        slots = defaults.dictionary(forKey: Self.slotsKey) as? [String: Int]
            ?? Dictionary(uniqueKeysWithValues: legacy.map { ($0, Int.max) })
        let previous = defaults.string(forKey: "xghostty.jumpServer.site")
        let addresses = defaults.stringArray(forKey: Self.key) ?? previous.map { [$0] } ?? []
        sites = addresses.compactMap { try? Self.origin($0) }.map { JumpSite(id: $0, defaults: defaults) }
    }

    static func origin(_ address: String) throws -> String {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.path),
              (1...65535).contains(parts.port ?? 443) else {
            throw JumpServerError(message: "请输入 HTTPS 站点根地址，例如 https://jms.example.com")
        }
        parts.path = ""
        parts.host = host.lowercased()
        if parts.port == 443 { parts.port = nil }
        guard let url = parts.url else { throw JumpServerError(message: "站点地址无效。") }
        return url.absoluteString
    }

    func add(_ address: String) throws -> JumpSite {
        let id = try Self.origin(address)
        if let existing = sites.first(where: { $0.id == id }) { return existing }
        let site = JumpSite(id: id, defaults: defaults)
        sites.append(site)
        defaults.set(sites.map(\.id), forKey: Self.key)
        defaults.removeObject(forKey: "xghostty.jumpServer.site")
        return site
    }

    func remove(_ site: JumpSite) {
        site.logout()
        site.forgetDisclosure()
        site.forgetCommands()
        JumpServerKeychain(origin: site.id).write(nil)
        site.transferEnabled = false
        site.showIP = false
        site.logEnabled = false
        sites.removeAll { $0 === site }
        parents.removeValue(forKey: site.id)
        defaults.set(parents, forKey: Self.parentsKey)
        slots.removeValue(forKey: site.id)
        defaults.set(slots, forKey: Self.slotsKey)
        defaults.set(sites.map(\.id), forKey: Self.key)
        defaults.removeObject(forKey: "xghostty.jumpServer.site")
    }
}
#endif

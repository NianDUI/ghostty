#if XGHOSTTY
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private struct LoginBrowser: NSViewRepresentable {
    let browser: WKWebView
    func makeNSView(context: Context) -> WKWebView { browser }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct JumpServerView: View {
    @ObservedObject var session: JumpServerSession
    let requiredSite: JumpSite?
    let onClose: () -> Void
    @State private var login: JumpSite?
    @State private var loginClient: JumpServerClient?
    @State private var lockedSite: JumpSite?
    @FocusState private var addressFocused: Bool
    @State private var address = ""
    @State private var message = ""
    private enum LoginMode { case external, system, embedded }
    @State private var mode = LoginMode.external
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("JumpServer", systemImage: "server.rack").font(.headline)
                Spacer()
                Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
            }
            Divider()
            if let lockedSite {
                JumpUnlockView(site: lockedSite, onClose: onClose) {
                    self.lockedSite = nil
                    start(lockedSite)
                }
            } else if let login, let client = loginClient {
                Text(login.id).foregroundStyle(.secondary)
                if client.oauth != nil {
                    Spacer()
                    if job != nil {
                        Text("请在浏览器完成授权，允许打开 XGhostty 后将自动加载资产。")
                        if mode == .external {
                            Button("取消本次授权") {
                                job?.cancel()
                                client.oauth?.logout(forget: false)
                            }
                        }
                    } else {
                        if JumpServerOAuth.handlesCallback {
                            Button("在默认浏览器打开授权页面") { start(login) }
                        } else {
                            Text("普通浏览器授权需要由 XGhostty 打开 jms2:// 链接。")
                            Text("设为默认后，其他 JumpServer 客户端的授权链接也会交给 XGhostty。选用系统授权可保留现有设置。")
                                .foregroundStyle(.secondary)
                            Button("将 XGhostty 设为 jms2 默认应用并打开网页") {
                                useDefaultBrowser(login)
                            }
                        }
                        HStack {
                            Button("使用系统授权") { start(login, mode: .system) }
                            Button("使用站点内嵌登录") { start(login, mode: .embedded) }
                        }
                    }
                    Spacer()
                } else {
                    LoginBrowser(browser: client.browser).id(ObjectIdentifier(client))
                    HStack {
                        Text("完成网页登录后验证身份，登录状态仅保留在本次应用运行期间。")
                        Spacer()
                        Button("验证并载入资产") { verify(login) }
                            .disabled(job != nil)
                    }
                }
            } else {
                HStack {
                    TextField("https://jms.example.com", text: $address)
                        .focused($addressFocused)
                        .onSubmit(addSite)
                    Button("添加站点", action: addSite).disabled(address.isEmpty)
                }
                ScrollView {
                    ForEach(session.sites) { site in
                        JumpSiteSettings(site: site, login: { connect(site) }, remove: { session.remove(site) })
                        Divider()
                    }
                }
                Text("系统浏览器登录会按站点策略保存到钥匙串。退出登录会清除凭证，已建立的 SSH 会话保持连接。")
                    .foregroundStyle(.secondary)
            }
            if job != nil { ProgressView().controlSize(.small) }
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
        }
        .padding(20)
        .frame(width: 800, height: 550)
        .onAppear {
            guard let requiredSite else { addressFocused = true; return }
            guard login == nil else { return }
            if requiredSite.locked { lockedSite = requiredSite } else { start(requiredSite) }
        }
        .onDisappear {
            job?.cancel()
            if let login, login.client === loginClient, login.profile == nil, !login.locked { login.logout() }
        }
    }

    private func addSite() {
        guard !address.isEmpty else { return }
        do {
            let site = try session.add(address)
            address = ""
            message = ""
            if site.profile == nil { connect(site) }
        } catch { message = JumpServerError.describe(error) }
    }

    private func connect(_ site: JumpSite) {
        Task { @MainActor in
            if site.canRetryRestore { await site.retryRestore() } else { await site.resume() }
            if site.locked {
                lockedSite = site
            } else if site.profile == nil, !site.signingIn, !site.canRetryRestore {
                start(site)
            }
        }
    }

    private func useDefaultBrowser(_ site: JumpSite) {
        mode = .external
        message = ""
        job = Task { @MainActor in
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "jms2")
                try Task.checkCancellation()
                guard JumpServerOAuth.handlesCallback else {
                    throw JumpServerError(message: "默认应用未更改，可改用系统授权。")
                }
                job = nil
                start(site)
            } catch {
                job = nil
                message = JumpServerError.describe(error)
            }
        }
    }

    private func start(_ site: JumpSite, mode: LoginMode = .external) {
        self.mode = mode
        let systemBrowser = mode != .embedded
        do {
            try site.beginLogin(systemBrowser: systemBrowser, replacing: loginClient)
            loginClient = site.client
            message = ""
            login = site
            if mode == .system || (mode == .external && JumpServerOAuth.handlesCallback) { verify(site) }
        } catch { message = JumpServerError.describe(error) }
    }

    private func verify(_ site: JumpSite) {
        job = Task { @MainActor [site] in
            defer { job = nil }
            do {
                try await authenticate(site)
            } catch is CancellationError {
                message = "授权已取消。"
            } catch { message = JumpServerError.describe(error) }
        }
    }

    private func authenticate(_ site: JumpSite) async throws {
        if let oauth = site.client?.oauth {
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
                throw JumpServerError(message: "请在当前窗口重新打开授权页面。")
            }
            try await oauth.login(window: window, external: mode == .external, expired: site.expirationHandler(oauth))
        }
        if site.locked {
            lockedSite = site
            login = nil
            loginClient = nil
            return
        }
        try await site.authenticate()
        site.setShown(true)
        try Task.checkCancellation()
        login = nil
        loginClient = nil
        onClose()
    }
}

private struct JumpUnlockView: View {
    @ObservedObject var site: JumpSite
    let onClose, login: () -> Void
    @State private var password = ""
    @State private var message = ""
    @State private var working = false

    var body: some View {
        VStack(spacing: 12) {
            Text(site.label).font(.headline)
            if site.locked {
                SecureField("JumpServer 客户端锁屏密码", text: $password)
                    .onSubmit(unlock)
                Button("解锁", action: unlock).disabled(password.isEmpty || working)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
            Button("重新授权", action: login).disabled(working)
        }.frame(width: 340).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func unlock() {
        guard !working, !password.isEmpty else { return }
        working = true
        let value = password
        password = ""
        Task { @MainActor in
            defer { working = false }
            do {
                try await site.unlock(password: value)
                site.setShown(true)
                onClose()
            } catch { message = JumpServerError.describe(error) }
        }
    }
}

private struct JumpSiteSettings: View {
    @ObservedObject var site: JumpSite
    let login, remove: () -> Void
    @State private var confirming = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(site.label).font(.headline)
                Text(site.profile == nil ? "未连接" : site.username).foregroundStyle(.secondary)
                Spacer()
                if site.locked { Button("解锁", action: login) }
                if site.profile != nil || site.locked {
                    Button("退出登录") { site.logout() }
                } else {
                    Button(site.restoring ? "恢复中…" : (site.signingIn ? "授权中…" : "连接"), action: login)
                        .disabled(site.restoring || site.signingIn)
                }
                Button("移除") { confirming = true }
                    .confirmationDialog("移除 \(site.label)？工作区中的该站点引用将无法打开。",
                                        isPresented: $confirming, titleVisibility: .visible) {
                        Button("移除", role: .destructive, action: remove)
                    }
            }
            if !site.organizations.isEmpty {
                Picker("组织", selection: Binding(get: { site.org ?? "" }, set: { value in
                    Task { await site.switchOrg(value.isEmpty ? nil : value) }
                })) {
                    Text("站点当前组织").tag("")
                    ForEach(site.organizations) { Text($0.name).tag($0.id) }
                }.disabled(site.busy)
            }
            Toggle("会话列表显示 IP（会话名称）", isOn: $site.showIP)
            Toggle("允许终端文件传输（需同时授权上传和下载）", isOn: $site.transferEnabled)
            Toggle("允许本地会话日志（仍需开启全局日志）", isOn: $site.logEnabled)
            Text("请确认组织允许本地留存、网关支持传输审计后再启用。设置仅对新连接生效。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(8)
    }
}

struct JumpLoginCommandsView: View {
    @ObservedObject var site: JumpSite
    let asset: JumpSite.Asset
    let close: () -> Void
    @State private var settings: JumpSite.CommandSettings?
    @State private var drafts: [String: String] = [:]
    @State private var account = ""
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("登录后执行", systemImage: "terminal").font(.headline)
            Text("\(site.label)  /  \(asset.name)  ·  \(asset.address)").foregroundStyle(.secondary)
            if let settings {
                Picker("SSH 账号", selection: $account) {
                    ForEach(settings.accounts) { item in
                        if let id = item.id {
                            Text([item.name, item.username ?? item.alias].compactMap { $0 }
                                .joined(separator: " · ")).tag(id)
                        }
                    }
                }
                Text("每行一条。留空保存可取消该账号的自动执行。")
                TextEditor(text: Binding(get: { drafts[account] ?? "" }, set: { drafts[account] = $0 }))
                    .font(.system(size: 13, design: .monospaced))
                    .frame(height: 136).consoleEditorBox().id(account)
                Text("新连接、重连和工作区恢复时都会执行。命令以明文保存在本机，请勿填写密码或令牌。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if message.isEmpty {
                ProgressView("正在读取授权账号…").controlSize(.small)
            }
            if !message.isEmpty { Text(message).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存") {
                    guard let settings else { return }
                    do {
                        try site.saveCommands(settings, drafts: drafts)
                        close()
                    } catch { message = JumpServerError.describe(error) }
                }.keyboardShortcut(.defaultAction).disabled(settings == nil)
            }
        }
        .padding(20).frame(width: 500)
        .task {
            do {
                let result = try await site.commandSettings(for: asset)
                drafts = result.drafts
                account = result.preferred
                settings = result
            } catch { message = JumpServerError.describe(error) }
        }
    }
}

struct JumpTreeActions {
    let sortByName, numberSessions: Bool
    let collapseDescendants: Bool
    let login: (JumpSite?) -> Void
    let selection: Set<JumpTarget>
    let select: (Set<JumpTarget>) -> Void
    let open: ([JumpTarget], JumpAccountMode) -> Void
    let editCommands: (JumpSite, JumpSite.Asset) -> Void
    let focus, close: (JumpTarget) -> Void
    let opened, connected: Set<JumpTarget>
}

private extension UTType {
    static let jumpServerRow = UTType(exportedAs: "top.niandui.xghostty.jump-row", conformingTo: .data)
}

struct JumpDragRow: Equatable {
    let list, id: String
    let generation: UUID
}

struct JumpSiteTree<HeaderModifier: ViewModifier>: View {
    let headerModifier: HeaderModifier
    @ObservedObject var site: JumpSite
    let query: SessionSearch
    let actions: JumpTreeActions
    let depth: Int
    let below: Bool
    @Binding var dragging: JumpDragRow?
    let moveSite: () -> Void
    private var selected: Set<String> {
        Set(actions.selection.filter { $0.site == site.id }.map(\.asset))
    }

    @State private var dropTarget: JumpDragRow?
    @State private var position = DropPosition.before

    @ViewBuilder
    private func reorderable<Content: View>(_ row: Content, id: String, list: String, ids: [String]) -> some View {
        if query.isEmpty && !actions.sortByName && ids.count > 1 {
            let target = JumpDragRow(list: list, id: id, generation: site.generation)
            let accepts: (JumpDragRow) -> Bool = { $0.list == list && $0.generation == site.generation }
            let delegate = TreeDropDelegate(
                targetID: target, acceptsChildren: false,
                allowed: accepts,
                rowHeight: 25, dragging: $dragging, dropTargetId: $dropTarget, dropPosition: $position
            ) { source, placement in
                site.move(source.id, relativeTo: id, after: placement == .after, in: list, ids: ids)
            }
            row.contentShape(Rectangle()).overlay(alignment: position == .before ? .top : .bottom) {
                if dropTarget == target {
                    Rectangle().fill(Color.accentColor).frame(height: 2).allowsHitTesting(false)
                }
            }
            .onDrag {
                dragging = target
                let provider = NSItemProvider()
                let marker = Data(site.rowID.uuidString.utf8)
                provider.registerDataRepresentation(for: .jumpServerRow, visibility: .all) { complete in
                    complete(marker, nil)
                    return nil
                }
                return provider
            }
            .onDrop(of: [.jumpServerRow], delegate: delegate)
        } else {
            row
        }
    }

    @State private var selectionAnchor: String?
    @State private var notice = ""

    private func clearSelection() {
        selectionAnchor = nil
        if !selected.isEmpty { actions.select([]) }
    }

    private func toggleSite() {
        guard !site.signingIn, !site.restoring else { return }
        if site.profile != nil {
            if query.isEmpty { site.setShown(!site.disclosure.shown) }
            return
        }
        Task { @MainActor in
            if site.canRetryRestore { await site.retryRestore() } else { await site.resume() }
            if site.profile != nil {
                site.setShown(true)
            } else if !site.signingIn && !site.canRetryRestore {
                actions.login(site)
            }
        }
    }

    @State private var groupTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                HStack(spacing: 6) {
                    Button(action: toggleSite) {
                        Image(systemName: (site.disclosure.shown || !query.isEmpty) && site.profile != nil
                              ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9)).frame(width: 14, height: 14).foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }.accessibilityLabel("展开或折叠站点")
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack").foregroundStyle(.secondary)
                        Text(site.label).lineLimit(1).truncationMode(.middle)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: toggleSite)
                    .accessibilityAction { toggleSite() }
                }.disabled(site.restoring || site.signingIn)
                Spacer(minLength: 0)
                if site.busy || site.restoring || groupTask != nil { ProgressView().controlSize(.mini) }
                if site.profile != nil {
                    Button { Task { await site.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                        .disabled(site.busy).help("刷新授权资产")
                } else if site.signingIn {
                    Text("授权中…").font(.caption)
                }
            }
            .padding(.vertical, 4).padding(.horizontal, 8)
            .padding(.leading, depth == 0 ? 0 : CGFloat(depth) * 14 + 6)
            .contentShape(Rectangle())
            .contextMenu {
                Toggle("显示 IP（会话名称）", isOn: $site.showIP)
                if site.profile != nil {
                    Button("复制全部 IP") { copyIPs(site.inventory) }
                        .disabled(site.busy || groupTask != nil)
                    Divider()
                }
                Button("站点与文件传输设置…") { actions.login(nil) }
                Button(below ? "移到本地会话上方" : "移到本地会话下方", action: moveSite)
            }
            .modifier(headerModifier)
            .help([site.profile == nil ? "双击连接 " + site.id : site.id, site.username, site.organizations.first { $0.id == site.org }?.name]
                .compactMap { $0 }.joined(separator: " · "))
            if !site.message.isEmpty {
                Text(site.message).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                if site.canRetryRestore {
                    Button("重试恢复登录", action: toggleSite)
                } else if site.profile == nil && !site.signingIn && !site.restoring {
                    Button(site.locked ? "解锁" : "重新授权", action: toggleSite)
                }
                if site.profile != nil { Button("重新登录") { actions.login(site) } }
            }
            if site.profile != nil && (site.disclosure.shown || !query.isEmpty) {
                if selected.count > 1 {
                    HStack {
                        Button("打开选中 \(selected.count) 项") {
                            open(selectedAssets)
                        }
                        Button("复制 IP") { copyIPs(selectedAssets) }
                        Button("清空", action: clearSelection)
                    }.foregroundStyle(Color.accentColor).padding(.leading, 28 + CGFloat(depth) * 14)
                }
                if query.isEmpty {
                    folderLabel("全部资产 (\(site.inventory.count))", depth: 0,
                                expanded: site.disclosure.allAssets) { site.toggleAllAssets() }
                    .contextMenu {
                        Button("打开全部会话") { open(site.inventory) }
                        Button("复制全部 IP") { copyIPs(site.inventory) }.disabled(groupTask != nil)
                    }
                    if site.disclosure.allAssets { rows(site.inventory, depth: 1, list: "all") }
                    branch("", ancestors: [])
                } else {
                    rows(site.inventory.filter {
                        query.matches(name: $0.name, host: $0.address)
                    }, depth: 0, list: "search")
                }
            }
        }
        .buttonStyle(.plain)
        .onDisappear { groupTask?.cancel() }
        .onChange(of: query) { _ in clearSelection() }
        .onChange(of: site.generation) { _ in
            groupTask?.cancel()
            clearSelection()
        }
        .alert(notice, isPresented: Binding(get: { !notice.isEmpty }, set: { if !$0 { notice = "" } })) {
            Button("好", role: .cancel) {}
        }
    }

    private func folderLabel(_ name: String, depth: Int, expanded: Bool,
                             toggle: @escaping () -> Void) -> some View {
        SessionTreeLabel(depth: self.depth + depth + 1, displayTitle: name, host: nil, isGroup: true,
                         isExpanded: expanded, isConnected: false, isSelected: false, toggle: toggle)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture(count: 2).onEnded { toggle() })
    }

    private func branch(_ key: String, ancestors: Set<String>) -> AnyView {
        guard !ancestors.contains(key), let branch = site.branches[key] else { return AnyView(EmptyView()) }
        let list = "folders." + key
        let folders = actions.sortByName ? branch.folders.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        } : site.ordered(branch.folders, in: list)
        let ids = folders.map(\.id)
        return AnyView(VStack(alignment: .leading, spacing: 2) {
            ForEach(folders) { folder in
                let label = folderLabel(folder.name, depth: ancestors.count, expanded: site.disclosure.expanded.contains(folder.id)) {
                    site.toggle(folder.id, collapseDescendants: actions.collapseDescendants)
                }
                .contextMenu {
                    Button("打开本级会话") {
                        runGroupAction { open(try await site.group(folder.id, recursive: false)) }
                    }.disabled(groupTask != nil)
                    Button("打开全部会话") {
                        runGroupAction { open(try await site.group(folder.id)) }
                    }.disabled(groupTask != nil)
                    Divider()
                    Button("展开本级") {
                        runGroupAction { try await site.expand(folder.id, recursive: false) }
                    }.disabled(groupTask != nil)
                    Button("展开全部子组") {
                        runGroupAction { try await site.expand(folder.id, recursive: true) }
                    }.disabled(groupTask != nil)
                    Button("折叠全部子组") {
                        site.toggle(folder.id, collapseDescendants: true)
                    }.disabled(groupTask != nil || !site.disclosure.expanded.contains(folder.id))
                    Divider()
                    Button("复制名称") { copyText(folder.name) }
                    Button("复制全部 IP") {
                        runGroupAction { copyIPs(try await site.group(folder.id)) }
                    }.disabled(groupTask != nil)
                }
                reorderable(label, id: folder.id, list: list, ids: ids)
                if site.disclosure.expanded.contains(folder.id) {
                    if site.branches[folder.id] == nil {
                        Color.clear.frame(height: 0).task(id: site.generation) { await site.loadExpanded(folder.id) }
                    } else {
                        self.branch(folder.id, ancestors: ancestors.union([key]))
                    }
                }
            }
            if !branch.assetIDs.isEmpty { rows(branch.assetIDs.compactMap(site.asset), depth: ancestors.count, list: "assets." + key) }
        })
    }

    private var selectedAssets: [JumpSite.Asset] {
        let ids = selected
        return site.inventory.filter { ids.contains($0.id) }
    }

    private func runGroupAction(_ action: @escaping @MainActor () async throws -> Void) {
        guard groupTask == nil else { return }
        groupTask = Task { @MainActor in
            defer { groupTask = nil }
            do {
                try await action()
            } catch is CancellationError {
                return
            } catch { notice = JumpServerError.describe(error) }
        }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyIPs(_ assets: [JumpSite.Asset]) {
        let text = JumpSite.ipList(assets)
        guard !text.isEmpty else {
            notice = "没有可复制的 IP 地址。"
            return
        }
        copyText(text)
    }

    private func open(_ assets: [JumpSite.Asset]) {
        let targets = assets.filter { $0.isActive != false }.map(site.target)
        guard !targets.isEmpty else { notice = "没有可打开的会话。"; return }
        actions.open(targets, .automatic)
    }

    private func select(_ asset: JumpSite.Asset, in ordered: [JumpSite.Asset]) {
        let target = site.target(asset)
        let flags = NSEvent.modifierFlags
        if flags.contains(.shift), let anchor = selectionAnchor, selected.contains(anchor),
           let start = ordered.firstIndex(where: { $0.id == anchor }),
           let end = ordered.firstIndex(where: { $0.id == asset.id }) {
            actions.select(Set(ordered[min(start, end)...max(start, end)].map(site.target)))
            return
        }
        selectionAnchor = asset.id
        if flags.contains(.command) {
            var next = actions.selection.filter { $0.site == site.id }
            if !next.insert(target).inserted { next.remove(target) }
            actions.select(next)
        } else { actions.select([target]) }
    }

    private func rows(_ assets: [JumpSite.Asset], depth: Int, list: String) -> some View {
        let selected = self.selected
        let ordered = actions.sortByName ? assets.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        } : site.ordered(assets, in: list)
        let ids = ordered.map(\.id)
        return LazyVStack(alignment: .leading, spacing: 2) {
            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, asset in
                let target = site.target(asset)
                let opened = actions.opened.contains(target)
                let prefix = actions.numberSessions && query.isEmpty
                    ? formattedSessionNumber(index + 1, total: ordered.count) + ". " : ""
                let label = SessionTreeLabel(depth: self.depth + depth + 1, displayTitle: prefix + site.displayName(asset),
                                 host: site.showIP || query.isEmpty || asset.name == asset.address ? nil : asset.address,
                                 isGroup: false, isExpanded: false, isConnected: actions.connected.contains(target),
                                 isSelected: selected.contains(asset.id), toggle: {})
                .contentShape(Rectangle())
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    guard asset.isActive != false else { return }
                    actions.open([target], NSEvent.modifierFlags.contains(.option) ? .temporary : .automatic)
                })
                .simultaneousGesture(TapGesture(count: 1).onEnded {
                    select(asset, in: ordered)
                })
                .contextMenu {
                    if selected.count > 1 && selected.contains(asset.id) {
                        Button("打开选中 \(selected.count) 项") { open(selectedAssets) }
                        Button("复制选中 IP") { copyIPs(selectedAssets) }
                        Button("清空选择", action: clearSelection)
                    } else {
                        Button("打开会话") { open([asset]) }.disabled(asset.isActive == false)
                        if opened {
                            Button("切到已打开") { actions.focus(target) }
                            Button("关闭会话", role: .destructive) { actions.close(target) }
                        }
                        Divider()
                        if asset.isActive != false {
                            Button("临时选择账号连接…") { actions.open([target], .temporary) }
                            Button("选择账号并记住…") { actions.open([target], .remember) }
                            Button("登录后执行…") { actions.editCommands(site, asset) }
                            Divider()
                        }
                        Button("复制名称") { copyText(asset.name) }
                        Button(JumpSite.ipList([asset]).isEmpty ? "复制地址" : "复制 IP") {
                            copyText(asset.address)
                        }.disabled(asset.address.isEmpty)
                    }
                }
                .help("\(asset.name) · \(asset.address) · ⌥ 双击临时选账号 · ⌘ 点按多选 · ⇧ 同组连续选择")
                reorderable(label, id: asset.id, list: list, ids: ids)
            }
        }
    }
}
#endif

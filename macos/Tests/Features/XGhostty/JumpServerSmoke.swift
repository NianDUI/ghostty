#if JMS_SMOKE
// Run with macos/Tests/Features/XGhostty/run-jumpserver-smoke.sh
import WebKit

@main
struct JumpServerSmoke {
    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        precondition(SessionSearch("  ").isEmpty)
        precondition(SessionSearch("  02. HK-test-01  ").matches(name: "hk-test-01"))
        precondition(SessionSearch("支付 api").matches(name: "API 支付服务"))
        precondition(SessionSearch("api 10.20").matches(name: "API 服务", host: "10.20.0.1"))
        precondition(SessionSearch("20.0").matches(name: "服务", host: "10.20.0.1"))
        precondition(!SessionSearch("web 10.20").matches(name: "API", host: "10.20.0.1"))
        for badSite in ["http://example.invalid", "https://user:pass@example.invalid", "https://example.invalid/path"] {
            precondition((try? JumpServerClient(address: badSite)) == nil)
        }
        let attempt = JumpServerOAuth.Attempt(client: "test")
        guard let origin = URL(string: "https://example.invalid") else { fatalError() }
        try await JumpOAuthFixture.verify(origin: origin)
        let login = attempt.authorize(origin)
        precondition(login.absoluteString.contains("code_challenge_method=S256"))
        precondition(login.absoluteString.contains("response_type=code"))
        precondition(!login.absoluteString.contains(attempt.verifier))
        let callback = "jms2://auth/callback?state=\(attempt.state)&code=fixture%2B"
        guard let valid = URL(string: callback) else { fatalError() }
        let external = JumpServerOAuth(site: origin)
        let returned = try await external.openExternal(login) { opened in
            precondition(opened == login)
            precondition(!JumpServerOAuth.receive(URL(string: callback + "&state=other")!))
            precondition(!JumpServerOAuth.receive(URL(string: "jms2://auth/callback?state=wrong&code=a")!))
            precondition(!JumpServerOAuth.receive(URL(string: callback.replacingOccurrences(of: "auth/", with: "other/"))!))
            precondition(JumpServerOAuth.receive(valid))
            precondition(!JumpServerOAuth.receive(valid))
            return true
        }
        precondition(returned == valid)
        do {
            _ = try await external.openExternal(login) { _ in false }
            fatalError("failed browser launch should throw")
        } catch is JumpServerError {}
        precondition(!JumpServerOAuth.receive(valid))
        do {
            _ = try await external.openExternal(login) { _ in
                external.logout(forget: false)
                return true
            }
            fatalError("cancelled callback should throw")
        } catch is CancellationError {}
        precondition(!JumpServerOAuth.receive(valid))
        let body = try attempt.exchange(valid)
        let parameters = String(data: body, encoding: .utf8) ?? ""
        precondition(parameters.contains("code_verifier=" + attempt.verifier) && parameters.contains("code=fixture%2B"))
        let invalid = [callback + "&code=other", callback + "&error=denied", callback + "&state=bad",
                       callback.replacingOccurrences(of: "auth/", with: "foreign/"),
                       callback.replacingOccurrences(of: attempt.state, with: "bad")]
        for raw in invalid {
            guard let url = URL(string: raw) else { fatalError() }
            precondition((try? attempt.exchange(url)) == nil)
        }
        let suite = "test.JumpServer." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError() }
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = JumpServerSession(defaults: defaults)
        let site = try session.add("https://Example.invalid:443/")
        let same = try session.add("https://example.invalid")
        precondition(site === same)
        let second = try session.add("https://other.invalid")
        let demo = JumpSite.Asset(id: "demo", name: "web", address: "192.0.2.1", orgId: nil, isActive: true)
        let ipv6 = JumpSite.Asset(id: "v6", name: "db", address: "2001:db8::1", orgId: nil, isActive: false)
        let dns = JumpSite.Asset(id: "dns", name: "web", address: "example.invalid", orgId: nil, isActive: true)
        precondition(JumpSite.ipList([demo, dns, ipv6]) == "192.0.2.1\n2001:db8::1")
        precondition(JumpSite.ipList([dns]).isEmpty)
        precondition(site.displayName(demo) == "web")
        site.showIP = true
        precondition(site.displayName(demo) == "192.0.2.1（web）" && !second.showIP)
        session.place(second, at: 2)
        session.place(site, at: 2, relativeTo: second, after: true)
        let restoredSites = JumpServerSession(defaults: defaults)
        precondition(restoredSites.sites.last?.showIP == true)
        precondition(restoredSites.sites.map(\.id) == [second.id, site.id])
        precondition(restoredSites.slot(second, roots: 4) == 2)
        precondition(restoredSites.slot(second, roots: 1) == 1)
        let localGroup = UUID()
        session.place(site, at: 0, parent: localGroup)
        let nested = JumpServerSession(defaults: defaults)
        precondition(nested.parent(of: site, groups: [localGroup]) == localGroup)
        precondition(nested.parent(of: site, groups: []) == nil)
        precondition(nested.parent(of: second, groups: [localGroup]) == nil)
        session.place(site, at: 0)
        precondition(JumpServerSession(defaults: defaults).parent(of: site, groups: [localGroup]) == nil)
        session.place(second, at: Int.max)
        precondition(JumpServerSession(defaults: defaults).slot(second, roots: 4) == 4)
        try site.beginLogin()
        try second.beginLogin()
        guard let client = site.client else { fatalError() }
        precondition(client.browser.configuration.websiteDataStore !== second.client?.browser.configuration.websiteDataStore)
        session.place(second, at: 1, parent: localGroup)
        session.remove(second)
        precondition(JumpServerSession(defaults: defaults).parent(of: second, groups: [localGroup]) == nil)
        precondition(JumpServerSession(defaults: defaults).slots[second.id] == nil)
        precondition(JumpServerSession(defaults: defaults).sites.count == 1)
        do {
            try site.beginLogin(systemBrowser: true)
            fatalError("Concurrent sign-in replaced the first login")
        } catch is JumpServerError {
            precondition(site.client === client && site.signingIn)
        }
        let browser = client.browser
        browser.stopLoading()
        browser.loadHTMLString("<html></html>", baseURL: client.site)
        for _ in 0..<100 where browser.isLoading {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let mock = """
        const id = '00000000-0000-4000-8000-000000000001';
        window.calls = 0;
        window.cancelled = 0;
        window.urls = 0;
        window.flow = '';
        const pending = step => ({id,is_active:false,acl:{requirements:{[step]:'pending'},
            mfa_methods:[{value:'sms',challenge_required:true}]}});

        window.fetch = async (url, options) => {
            const path = url.pathname;
            const ok = data => new Response(JSON.stringify(data));
            if (path.endsWith('/profile/')) return ok({id,username:'alice'});
            if (path.endsWith('/permissions/')) return ok({workbench_orgs:[{id:'org',name:'Production'}]});
            if (path.endsWith('/tree/')) {
                const q = url.searchParams;
                const parent = q.get('parent_key');
                if (!parent && !q.has('node_cursor')) return ok({results:[{id:'1',name:'root',isParent:true}],
                    node_pagination:{has_more:true,next:'?node_cursor=next'}});
                if (!parent && q.get('node_cursor')==='next') return ok({results:[{id:'2',name:'other',isParent:true}]});
                if (parent==='1' && !q.has('include_assets'))
                    return ok({results:[{id:'1:1',name:'child',isParent:true},
                                        {id:'1:2',name:'other child',isParent:true}]});
                if (parent==='1' && q.has('include_assets')) return ok({results:[]});
                if (q.has('asset_offset')) return ok({results:[{id:'xyz',meta:{data:{id}}}]});
                if (q.has('include_assets')) return ok({results:[],asset_pagination:{has_more:true,next_offset:1}});
                return ok({results:[]});
            }
            if (path.endsWith('/assets/') && ['a&b',''].includes(url.searchParams.get('search'))) {
                return ok({count:1,results:[{id,org_id:'org',name:'demo',address:'192.0.2.1'}]});
            }
            if (options.headers['X-JMS-ORG'] !== 'org') throw Error('organization');
            if (path.endsWith('/assets/'+id+'/')) {
                return ok({id,name:'demo',address:'192.0.2.1',org_id:'org',permed_protocols:[{name:'ssh'}],permed_accounts:[{id,alias:'root'},{alias:'@INPUT'},
                    ...(window.extra ? [{id:'alternate',alias:'ops'}] : [])]});
            }
            if (path.endsWith('/connection-token/')) {
                const body = JSON.parse(options.body);
                if (body.connect_method !== 'ssh_client' || body.asset !== id) throw Error('token');
                if (url.searchParams.get('acl_stepwise')!=='true') throw Error('stepwise');
                window.calls++;
                window.flow = body.account;
                if (body.account==='workflow') return new Response(JSON.stringify(pending('reason')),{status:400});
                if (body.account==='reject') return ok(pending('review'));
                if (body.account==='cancel') return ok(pending('review'));
                if (body.account==='review') return ok(pending('review'));
                const actions = window.readonly ? ['download'] : [{value:'upload'},'download'];
                return ok({id,is_active:true,actions,acl:{requirements:{review:[id,'alternate'].includes(body.account) ? 'passed' : 'pending'}}});
            }
            if (path.endsWith('/'+id+'/acl/')) {
                const body = JSON.parse(options.body);
                if (body.cancel) { window.cancelled++; return ok({}); }
                if (body.step==='reason' && body.reason==='work') return ok(pending('mfa'));
                if (body.step==='mfa' && body.mfa_type==='sms') {
                    if (body.mfa_send) { window.sent=true; return ok({}); }
                    if (window.sent && body.mfa_code==='test') return ok(pending('review'));
                }
                if (body.step==='review' && window.flow==='reject')
                    return ok({id,is_active:false,acl:{requirements:{review:'failed'},review_status:'rejected'}});
                if (body.step==='review' && window.flow==='workflow') {
                    if (!window.polled) { window.polled=true; return ok(pending('review')); }
                    return ok({id,is_active:true,acl:{requirements:{review:'passed'}}});
                }
                throw Error('ACL');
            }
            if (path.endsWith('/'+id+'/client-url/')) {
                window.urls++;
                const data = {protocol:'ssh',endpoint:{host:'gateway.example',port:'2222'},token:{id,value:'fake'}};
                return ok({url:'jms2://'+btoa(JSON.stringify(data))});
            }
            throw Error('unexpected request');
        };
        return true;
        """
        _ = try await browser.callAsyncJavaScript(mock, arguments: [:], in: nil, contentWorld: .defaultClient)
        let profile = try await client.profile()
        precondition(profile.username == "alice")
        try await site.authenticate()
        precondition(site.org == "org" && site.branches[""]?.folders.count == 2)
        precondition(!site.disclosure.shown && !site.disclosure.allAssets && site.disclosure.expanded.isEmpty)
        let rootFolders = site.branches[""]?.folders ?? []
        site.move("2", relativeTo: "1", after: false, in: "folders.", ids: rootFolders.map(\.id))
        site.move(demo.id, relativeTo: ipv6.id, after: true, in: "assets.1", ids: [demo.id, ipv6.id])
        precondition(site.ordered([demo, ipv6, dns], in: "assets.1") == [ipv6, demo, dns])
        precondition(site.ordered([demo, ipv6], in: "assets.2") == [demo, ipv6])
        site.setShown(true)
        site.toggleAllAssets()
        site.toggle("1", collapseDescendants: false)
        site.toggle("1:1", collapseDescendants: false)
        await site.refresh()
        precondition(site.disclosure.shown && site.disclosure.allAssets && site.branches["1"] == nil)
        precondition(site.ordered(rootFolders, in: "folders.").map(\.id) == ["2", "1"])
        await site.loadExpanded("1")
        precondition(site.branches["1"]?.folders.first?.id == "1:1")
        site.toggle("1", collapseDescendants: true)
        precondition(site.disclosure.expanded.isEmpty)
        site.toggle("1", collapseDescendants: false)
        site.setShown(false)
        await site.switchOrg(nil)
        precondition(site.ordered([demo, ipv6], in: "assets.1") == [demo, ipv6])
        precondition(!site.disclosure.shown && !site.disclosure.allAssets && site.disclosure.expanded.isEmpty)
        await site.switchOrg("org")
        precondition(site.ordered([demo, ipv6], in: "assets.1") == [ipv6, demo])
        precondition(!site.disclosure.shown && site.disclosure.allAssets && site.disclosure.expanded == ["1"])
        site.setShown(true)
        precondition(site.disclosure.allAssets && site.disclosure.expanded == ["1"])
        site.collapseAll()
        await site.refresh()
        precondition(!site.disclosure.shown && !site.disclosure.allAssets && site.disclosure.expanded.isEmpty)
        let direct = try await site.group("1", recursive: false)
        precondition(direct.isEmpty && site.branches["1:1"] == nil)
        let group = try await site.group("1")
        precondition(JumpSite.ipList(group) == "192.0.2.1" && site.disclosure.expanded.isEmpty)
        try await site.expand("1", recursive: false)
        precondition(site.disclosure.expanded == ["1"])
        try await site.expand("1", recursive: true)
        precondition(site.disclosure.expanded == ["1", "1:1", "1:2"])
        site.toggle("1", collapseDescendants: true)
        precondition(site.disclosure.expanded.isEmpty)
        precondition(group.count == 1 && group == site.inventory)
        let page = try await client.assets(search: "a&b", offset: 0)
        let asset = page.results[0]
        let (_, accounts) = try await client.detail(asset)
        precondition(accounts.count == 1 && accounts[0].id == asset.id)
        let ticket = try await client.ticket(asset, account: asset.id)
        precondition(ticket.endpoint.port == 2222 && ticket.token.value == "fake")
        let blocked = try? await client.ticket(asset, account: "review")
        precondition(blocked == nil)
        for host in ["-option", "x;echo", "x\n", "host name"] {
            let data: [String: Any] = ["protocol": "ssh", "endpoint": ["host": host, "port": 22],
                                       "token": ["id": asset.id, "value": "fake"]]
            let url = "jms2://" + (try JSONSerialization.data(withJSONObject: data)).base64EncodedString()
            precondition((try? JumpServerTicket.parse(url, id: asset.id)) == nil)
        }
        let target = site.target(asset)
        let noPrompt: (JumpSite.Asset, [JumpServerClient.Account], String?) -> String? = { _, _, _ in
            fatalError("unexpected account prompt")
        }
        let batch = JumpBatchAccount()
        let alpha = JumpServerClient.Account(id: "one", username: "ops", alias: "alpha", name: "Ops")
        let beta = JumpServerClient.Account(id: "two", username: "ops", alias: "beta", name: "Ops")
        let admin = JumpServerClient.Account(id: "three", username: "admin", alias: "admin", name: "Admin")
        let selected = try batch.select([admin, alpha]) { alpha.id }
        let secondID = try batch.select([admin, beta]) { fatalError("duplicate prompt") }
        precondition(selected == "one" && secondID == "two")
        let absent = try? batch.select([admin]) { fatalError() }
        let ambiguous = try? batch.select([beta, beta]) { fatalError() }
        precondition(absent == nil && ambiguous == nil)
        let stopped = JumpBatchAccount()
        _ = try? stopped.select([alpha]) { nil }
        precondition(stopped.cancelled)
        let cancelledBatch = try? stopped.select([beta]) { fatalError() }
        precondition(cancelledBatch == nil)
        let first = try await site.connect(target, account: nil, choose: .automatic, picker: noPrompt)
        precondition(!first.transferEnabled && first.ticket.allowsTransfer)
        site.transferEnabled = true
        let retry = try await site.connect(target, account: "removed", choose: .automatic) { _, accounts, stale in
            precondition(stale == "removed")
            return accounts.first?.id
        }
        precondition(retry.reference == first.reference && retry.transferEnabled)
        _ = try await browser.callAsyncJavaScript("window.readonly=true; return true;",
                                                  arguments: [:], in: nil, contentWorld: .defaultClient)
        let restricted = try await site.connect(target, account: nil, choose: .automatic, picker: noPrompt)
        precondition(!restricted.transferEnabled)
        let path = "/opt/homebrew/bin/trzsz"
        let plain = first.launch(trzszPath: path, trzsz: true, zmodem: true)
        let deniedTransfer = restricted.launch(trzszPath: path, trzsz: true, zmodem: true)
        precondition(plain.status.contains("站点设置") && deniedTransfer.status.contains("授权"))
        precondition(!deniedTransfer.wrapped && !deniedTransfer.fallback)
        precondition(plain.command.contains(first.readyMarker) && first.readyMarker != retry.readyMarker)
        let retrySSH = plain.command.replacingOccurrences(of: first.readyMarker, with: retry.readyMarker)
        precondition(plain.command.replacingOccurrences(of: first.readyMarker, with: restricted.readyMarker)
                     == deniedTransfer.command)
        precondition(plain.command.hasSuffix("-p 2222 -l JMS-" + asset.id + " -- gateway.example"))
        precondition(!plain.command.contains(ticket.token.value))
        let wrapped = retry.launch(trzszPath: path, trzsz: true, zmodem: false)
        precondition(wrapped.command == "'" + path + "' -d " + retrySSH && wrapped.wrapped && wrapped.fallback)
        let fallback = retry.launch(trzszPath: nil, trzsz: true, zmodem: true)
        precondition(fallback.command == retrySSH && fallback.fallback && !fallback.wrapped)
        let allOff = retry.launch(trzszPath: path, trzsz: false, zmodem: false)
        precondition(!allOff.wrapped && !allOff.fallback && allOff.status.contains("控制台"))
        precondition(wrapped.status.contains("trzsz") && fallback.status.contains("ZMODEM"))
        let calls = try await browser.callAsyncJavaScript("return window.calls;",
                                                         arguments: [:], in: nil, contentWorld: .defaultClient)
        precondition(calls as? Int == 5)
        let prompt: JumpServerClient.Prompt = { step in
            switch step {
            case .reason: return "work"
            case .method(let methods): return methods.first?.value
            case .code: return "test"
            case .review, .waiting: return ""
            }
        }
        let approved = try await client.ticket(asset, account: "workflow", prompt: prompt)
        precondition(approved.token.id == asset.id)
        let denied = try? await client.ticket(asset, account: "reject", prompt: prompt)
        let cancelled = try? await client.ticket(asset, account: "cancel") { _ in nil }
        precondition(denied == nil && cancelled == nil)
        let stats = try await browser.callAsyncJavaScript("return [window.cancelled,window.urls];",
                                                         arguments: [:], in: nil, contentWorld: .defaultClient)
        precondition(stats as? [Int] == [3, 5])
        _ = try await browser.callAsyncJavaScript("window.extra=true; return true;",
                                                  arguments: [:], in: nil, contentWorld: .defaultClient)
        let settings = try await site.commandSettings(for: asset)
        precondition(settings.preferred == asset.id && settings.drafts.count == 2)
        try site.saveCommands(settings, drafts: [asset.id: " cd /tmp \r\n \n pwd "])
        let configured = try await site.commandSettings(for: asset)
        precondition(configured.drafts[asset.id] == "cd /tmp\npwd")
        let temporary = try await site.connect(target, account: nil, choose: .temporary) { _, _, saved in
            precondition(saved == asset.id)
            return "alternate"
        }
        precondition(temporary.reference.account == "alternate" && temporary.loginCommands.isEmpty)
        let normal = try await site.connect(target, account: nil, choose: .automatic, picker: noPrompt)
        precondition(normal.reference == first.reference && normal.loginCommands == ["cd /tmp", "pwd"])
        precondition(!normal.launch(trzszPath: nil, trzsz: false, zmodem: false).command.contains("cd /tmp"))
        let reconnect = try await site.connect(target, account: asset.id, choose: .automatic, picker: noPrompt)
        precondition(reconnect.loginCommands == normal.loginCommands)
        try site.saveCommands(configured, drafts: [asset.id: "  "])
        let cleared = try await site.connect(target, account: asset.id, choose: .automatic, picker: noPrompt)
        precondition(cleared.loginCommands.isEmpty)
        _ = try await site.connect(target, account: nil, choose: .remember) { _, _, _ in "alternate" }
        let remembered = try await site.connect(target, account: nil, choose: .automatic, picker: noPrompt)
        precondition(remembered.reference == temporary.reference)
        let wrong = JumpTarget(site: target.site, user: "other", org: target.org, asset: target.asset)
        let mismatch = try? await site.connect(wrong, account: nil, choose: .automatic, picker: noPrompt)
        precondition(mismatch == nil)
        let node = UUID()
        let entries: [WorkspaceEntry] = [.shell, .jump(first.reference), .session(node), .jump(first.reference), .sftp(node)]
        let workspace = Workspace(name: "demo", entries: entries)
        let data = try JSONEncoder().encode(workspace)
        let decoded = try JSONDecoder().decode(Workspace.self, from: data)
        precondition(decoded.orderedEntries == entries)
        precondition(String(data: data, encoding: .utf8)?.contains("fake") == false)
        let legacy = #"{"id":"\#(UUID())","name":"old","sessionIds":["\#(node)"]}"#
        let old = try JSONDecoder().decode(Workspace.self, from: Data(legacy.utf8))
        precondition(old.orderedEntries == [.session(node)])
        var layout = ConsoleLayout()
        layout.lastEntries = entries
        let restored = try JSONDecoder().decode(ConsoleLayout.self, from: JSONEncoder().encode(layout))
        precondition(restored.lastEntries == entries)
        var fires = 0
        let watcher = SFTPReadyWatcher(marker: "XGhostty-JMS-connected") { fires += 1 }
        watcher.feed(Data("XGhostty-JMS-".utf8))
        watcher.feed(Data(("connected" + String(repeating: "a", count: 512)).utf8))
        watcher.feed(Data("XGhostty-JMS-connected".utf8))
        try await Task.sleep(nanoseconds: 20_000_000)
        precondition(fires == 1)
        var sent = 0
        let shell = JumpShellWatcher(marker: normal.readyMarker) { if $0 { sent += 1 } }
        shell.feed(Data("[local ~]$ ".utf8))
        shell.feed(Data(normal.readyMarker.prefix(12).utf8))
        shell.feed(Data((normal.readyMarker.dropFirst(12) + "\r\nPassword: ").utf8))
        try await Task.sleep(nanoseconds: 220_000_000)
        precondition(sent == 0)
        shell.feed(Data("\r\n\u{1b}[32m[user@host ~]".utf8))
        shell.feed(Data("$ \u{1b}[0m\u{1b}[?2004h".utf8))
        try await Task.sleep(nanoseconds: 220_000_000)
        precondition(sent == 1)
        shell.feed(Data("[user@host ~]$ ".utf8))
        let cancelledShell = JumpShellWatcher(marker: normal.readyMarker) { if $0 { sent += 1 } }
        cancelledShell.feed(Data((normal.readyMarker + "\nroot@host# ").utf8))
        cancelledShell.cancelForInput()
        cancelledShell.feed(Data("other@host$ ".utf8))
        try await Task.sleep(nanoseconds: 220_000_000)
        precondition(sent == 1)
        site.logout()
        precondition(site.client == nil && site.inventory.isEmpty && site.branches.isEmpty)
        print("JumpServer smoke passed")
    }
}
#endif

#if XGHOSTTY
import AppKit

/// Created per connection. Only user-entered values go back to the token issuer.
@MainActor
final class JumpServerApproval {
    private weak var parent: NSWindow?
    private let target: String
    private var waiting: NSAlert?
    private(set) var cancelled = false

    init(parent: NSWindow?, target: String) {
        self.parent = parent
        self.target = target
    }

    func finish() {
        if let waiting, let parent, parent.attachedSheet === waiting.window {
            parent.endSheet(waiting.window, returnCode: .stop)
        }
        waiting = nil
    }

    func answer(_ challenge: JumpServerClient.Challenge) -> String? {
        guard !cancelled, let parent else { return nil }
        let alert = NSAlert()
        alert.informativeText = target
        let field = NSRect(x: 0, y: 0, width: 330, height: 26)
        if case .waiting = challenge {
            if waiting == nil {
                alert.messageText = "等待 JumpServer 工单审批…"
                alert.addButton(withTitle: "取消申请")
                waiting = alert
                alert.beginSheetModal(for: parent) { [weak self] result in
                    if result != .stop { self?.cancelled = true }
                }
            }
            return ""
        }
        finish()
        var result: () -> String? = { "" }
        switch challenge {
        case .reason:
            alert.messageText = "请输入连接原因"
            let input = NSTextField(frame: field)
            input.placeholderString = "必填，最多 4096 个字符"
            alert.accessoryView = input
            result = { input.stringValue }
        case .method(let methods):
            alert.messageText = "选择身份验证方式"
            let menu = NSPopUpButton(frame: field)
            for method in methods {
                let suffix = method.challengeRequired == true ? "（发送验证码）" : ""
                menu.menu?.addItem(withTitle: (method.label ?? method.value) + suffix, action: nil, keyEquivalent: "")
            }
            menu.selectItem(at: 0)
            alert.accessoryView = menu
            result = { methods.indices.contains(menu.indexOfSelectedItem) ? methods[menu.indexOfSelectedItem].value : nil }
        case .code(let method):
            alert.messageText = "输入验证码 · \(method.label ?? method.value)"
            let input = NSSecureTextField(frame: field)
            alert.accessoryView = input
            result = { input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
        case .review:
            alert.messageText = "向 JumpServer 提交连接审批？"
        case .waiting:
            return nil
        }
        alert.addButton(withTitle: "继续")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = alert.accessoryView
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return result()
    }
}
#endif

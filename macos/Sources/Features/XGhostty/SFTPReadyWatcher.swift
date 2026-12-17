#if XGHOSTTY
import Foundation

// PTY chunks may split a UTF-8 scalar. Preserve the ASCII prompt and marker in that case.
private func promptText(_ data: Data) -> String {
    String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
}

/// SFTP 提示符或 JumpServer SSH 完成认证后的本地标记探测器。
///
/// **背景**：sftp 不会发 OSC 7（远端没有交互登录 shell 上报 `$PWD`），所以 ssh 那套靠 `$pwd`
/// 首次上报来判定「登录成功」的机制对 sftp 失效——sftp 标签会永远停在「连接中」转圈。
///
/// **做法**：复用输出多订阅分发器（[[OutputDispatch]]，与会话日志 / expect 并存），扫描 pty 输出里
/// 首个 `sftp>` 提示符，命中即视为已登录、在主线程回调一次（之后自动失活，撤订阅由控制器负责）。
///
/// **线程模型**：`feed` 由分发器在 termio 线程调用；`fired`/`tail` 用 `lock` 保护，回调切回主线程。
final class SFTPReadyWatcher {
    private let onReady: () -> Void
    private let lock = NSLock()
    private var fired = false
    private var tail = ""

    private let marker: String

    init(marker: String = "sftp>", onReady: @escaping () -> Void) {
        self.marker = marker
        self.onReady = onReady
    }

    /// termio 线程：累积近窗扫描 `sftp>`，命中后主线程回调一次（仅一次）。
    func feed(_ data: Data) {
        lock.lock()
        if fired { lock.unlock(); return }
        let chunk = tail + promptText(data)
        tail = String(chunk.suffix(marker.count))
        guard chunk.contains(marker) else { lock.unlock(); return }
        fired = true
        lock.unlock()
        DispatchQueue.main.async { [onReady] in onReady() }
    }
}

/// OpenSSH LocalCommand marks gateway authentication, not a ready asset shell.
/// Require a separate, stable prompt after it before sending any saved input.
@MainActor
final class JumpShellWatcher {
    private let marker: String
    private var authenticated = false
    private var tail = ""
    private var pending: DispatchWorkItem?
    private var completion: ((Bool) -> Void)?

    init(marker: String, completion: @escaping (Bool) -> Void) {
        self.marker = marker
        self.completion = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in self?.finish(false) }
    }

    func feed(_ data: Data) {
        guard completion != nil else { return }
        pending?.cancel()
        tail += promptText(data)
        if !authenticated {
            guard let range = tail.range(of: marker) else {
                tail = String(tail.suffix(marker.count))
                return
            }
            authenticated = true
            tail = String(tail[range.upperBound...])
        }
        tail = String(tail.suffix(2048))
        let plain = tail.replacingOccurrences(of: #"\x1B\][^\x07\x1B]*(?:\x07|\x1B\\)|\x1B\[[0-?]*[ -/]*[@-~]"#,
                                              with: "", options: .regularExpression)
        let line = plain.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).last ?? ""
        guard let last = line.trimmingCharacters(in: .whitespaces).last,
              "$#%❯➜".contains(last) else { return }
        if last == "%", line.trimmingCharacters(in: .whitespaces).dropLast().last?.isNumber == true { return }
        let work = DispatchWorkItem { [weak self] in self?.finish(true) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func cancelForInput() { finish(false) }

    func finish(_ ready: Bool) {
        pending?.cancel()
        pending = nil
        let done = completion
        completion = nil
        done?(ready)
    }
}
#endif

#if os(macOS)
import Foundation
import SwiftUI

struct SSHImagePasteSettings: Codable, Equatable {
    static let defaultMaxImageBytes = 20 * 1024 * 1024

    var enabled: Bool = false
    var maxImageBytes: Int = defaultMaxImageBytes
    var remoteBaseDirectory: String = "/tmp"
    var mapping: SSHPathMapping?
}

struct SSHPathMapping: Codable, Equatable {
    var enabled = true
    var hosts = ""
    var rules = "~/WorkSpace = /WorkSpace\n~/Downloads = /Downloads"

    private var targets: [String] {
        hosts.lowercased().split { $0 == "," || $0.isWhitespace }.map(String.init)
    }

    func matches(destination: String, checksSharedMounts: Bool = false) -> Bool {
        guard enabled, let host = destination.split(separator: "@").last else { return false }
        return targets.isEmpty ? checksSharedMounts : targets.contains(host.lowercased())
    }

    private var directories: [String: String]? {
        var result = [String: String]()
        for line in rules.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, parts[0].hasPrefix("/") || parts[0].hasPrefix("~/"),
                  parts[1].hasPrefix("/"), !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !parts.contains(where: { $0.split(separator: "/").contains("..") }) else { return nil }
            let local = URL(fileURLWithPath: (parts[0] as NSString).expandingTildeInPath, isDirectory: true).path
            guard local != "/", result[local] == nil else { return nil }
            result[local] = parts[1] == "/" ? "" : "/" + parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        return result.isEmpty ? nil : result
    }

    var validationMessage: String? {
        guard enabled else { return nil }
        if targets.contains(where: { $0.contains(where: { "@/*?".contains($0) }) }) {
            return "请输入 SSH 主机名、别名或 IP，不含用户名或通配符。"
        }
        return directories == nil ? "每行填写一个不重复的本机目录 = 远端绝对目录，不能包含 ..。" : nil
    }

    func remotePath(_ path: String) -> String? {
        guard enabled, path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let directories,
              let root = directories.keys.filter({ path == $0 || path.hasPrefix($0 + "/") })
                .max(by: { $0.count < $1.count }), let remote = directories[root] else { return nil }
        let mapped = remote + path.dropFirst(root.count)
        return mapped.isEmpty ? "/" : mapped
    }
}

final class SSHImagePasteSettingsStore {
    static let shared = SSHImagePasteSettingsStore()

    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard,
         key: String = "ssh-image-paste-settings") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> SSHImagePasteSettings {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(SSHImagePasteSettings.self, from: data) else {
            return .init()
        }
        return value
    }

    func save(_ value: SSHImagePasteSettings) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}

enum SSHImagePasteSettingsValidation {
    static func message(remoteBaseDirectory raw: String) -> String? {
        let directory = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !directory.isEmpty else { return "请输入远程临时目录。" }
        guard directory.hasPrefix("/") else { return "远程临时目录必须是绝对路径。" }
        guard !directory.contains("\n"), !directory.contains("\r"), !directory.contains("\0") else {
            return "远程临时目录不能包含控制字符。"
        }
        return nil
    }
}

enum SSHImagePastePath {
    static func remotePath(baseDirectory: String, surfaceID: UUID, imageID: UUID) -> String {
        let base = baseDirectory == "/"
            ? ""
            : baseDirectory.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "/\(base)/\(surfaceID.uuidString.lowercased())/\(imageID.uuidString.lowercased()).png"
            .replacingOccurrences(of: "//", with: "/")
    }
}

/// 从本地 shell 的前台 `ssh ...` 命令提取建立第二条上传连接所需的参数。
/// 只保留连接相关选项，丢弃 `-t` 和目标后的远端命令。
enum SSHImagePasteRunningSSH {
    struct Connection {
        let arguments: [String]
        let destination: String
        let checksSharedMounts: Bool
    }

    static func uploadArguments(commandLine: String) -> [String]? {
        connection(commandLine: commandLine)?.arguments
    }

    static func connection(commandLine: String) -> Connection? {
        let tokens = shellWords(commandLine)
        guard let executable = tokens.first,
              (executable as NSString).lastPathComponent == "ssh" else { return nil }

        let valueOptions: Set<String> = ["-F", "-i", "-J", "-l", "-o", "-p"]
        let flagOptions: Set<String> = ["-4", "-6", "-C", "-q"]
        var connection: [String] = []
        var index = 1

        while index < tokens.count {
            let token = tokens[index]
            if token == "--" {
                index += 1
                break
            }
            if !token.hasPrefix("-") { break }
            if token == "-t" || token == "-tt" || token == "-T" {
                index += 1
                continue
            }
            if flagOptions.contains(token) {
                connection.append(token)
                index += 1
                continue
            }
            if valueOptions.contains(token) {
                guard index + 1 < tokens.count else { return nil }
                connection += [token, tokens[index + 1]]
                index += 2
                continue
            }
            if valueOptions.contains(where: { token.hasPrefix($0) && token.count > $0.count }) {
                connection.append(token)
                index += 1
                continue
            }
            // 未识别的 ssh 选项可能带参数，猜测会把远端命令误当目标，因此安全降级。
            return nil
        }

        guard index < tokens.count else { return nil }
        let target = tokens[index]
        let remote = tokens.dropFirst(index + 1).joined(separator: " ")
        let check = "sudo -n /usr/local/sbin/ensure-workspace && cd /WorkSpace"
        let checksSharedMounts = remote.hasPrefix(check + "/") || remote.hasPrefix(check + " ") || remote == check
        let arguments = [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new",
        ] + connection + [target]
        return Connection(arguments: arguments, destination: target, checksSharedMounts: checksSharedMounts)
    }

    /// Ghostty 返回的前台 PID 可能是 trzsz/login 包装层；沿它的子进程树寻找真正的 ssh。
    static func uploadArguments(processList: String, rootPID: Int) -> [String]? {
        connection(processList: processList, rootPID: rootPID)?.arguments
    }

    static func connection(processList: String, rootPID: Int) -> Connection? {
        struct Entry {
            var pid: Int
            var parentPID: Int
            var command: String
        }

        let entries: [Entry] = processList.split(separator: "\n").compactMap { line in
            let fields = line.split(maxSplits: 2, whereSeparator: { $0.isWhitespace })
            guard fields.count == 3,
                  let pid = Int(fields[0]),
                  let parentPID = Int(fields[1]) else { return nil }
            return Entry(pid: pid, parentPID: parentPID, command: String(fields[2]))
        }
        let byPID = Dictionary(uniqueKeysWithValues: entries.map { ($0.pid, $0) })
        let children = Dictionary(grouping: entries, by: \Entry.parentPID)
        var queue = [rootPID]
        var visited: Set<Int> = []

        while !queue.isEmpty {
            let pid = queue.removeFirst()
            guard visited.insert(pid).inserted else { continue }
            if let entry = byPID[pid],
               let ssh = connection(commandLine: entry.command) {
                return ssh
            }
            queue.append(contentsOf: children[pid, default: []].map(\.pid))
        }
        return nil
    }

    private static func shellWords(_ input: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false

        for character in input {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
            } else if let activeQuote = quote {
                if character == activeQuote { quote = nil } else { current.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character.isWhitespace {
                if !current.isEmpty {
                    words.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        if !current.isEmpty { words.append(current) }
        return words
    }
}

struct SSHImagePasteSettingsView: View {
    let allowedImageSizes: [Int]
    let onSave: (SSHImagePasteSettings) -> Void
    let onCancel: () -> Void

    @State private var mapping: SSHPathMapping
    @State private var enabled: Bool
    @State private var maxImageBytes: Int
    @State private var remoteBaseDirectory: String

    init(settings: SSHImagePasteSettings,
         allowedImageSizes: [Int] = [5, 10, 20, 50].map { $0 * 1024 * 1024 },
         onSave: @escaping (SSHImagePasteSettings) -> Void,
         onCancel: @escaping () -> Void) {
        _mapping = State(initialValue: settings.mapping ?? SSHPathMapping())
        _enabled = State(initialValue: settings.enabled)
        _maxImageBytes = State(initialValue: settings.maxImageBytes)
        _remoteBaseDirectory = State(initialValue: settings.remoteBaseDirectory)
        self.allowedImageSizes = allowedImageSizes
        self.onSave = onSave
        self.onCancel = onCancel
    }

    private var validationMessage: String? {
        if let message = mapping.validationMessage { return message }
        return enabled
            ? SSHImagePasteSettingsValidation.message(remoteBaseDirectory: remoteBaseDirectory)
            : nil
    }

    private var normalizedDirectory: String {
        let value = remoteBaseDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.count > 1 else { return value }
        return value.hasSuffix("/") ? String(value.dropLast()) : value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("SSH 图片粘贴设置").font(.headline)
            Text("在直接运行 SSH 的终端中，把 macOS 剪贴板图片上传到远端并填入文件路径。")
                .font(.system(size: 11)).foregroundStyle(.secondary)

            Toggle("用 Ctrl+V 上传剪贴板图片", isOn: $enabled)

            Divider()

            labeled("单张图片上限") {
                Picker("单张图片上限", selection: $maxImageBytes) {
                    ForEach(allowedImageSizes, id: \.self) { bytes in
                        Text("\(bytes / 1024 / 1024) MiB").tag(bytes)
                    }
                }
                .labelsHidden()
                .frame(width: 120, alignment: .leading)
                .disabled(!enabled)
            }

            labeled("远程临时目录") {
                TextField("/tmp", text: $remoteBaseDirectory)
                    .sshImagePasteFieldBox()
                    .disabled(!enabled)
            }

            Text("实际路径：\(normalizedDirectory)/<会话 ID>/<图片 ID>.png")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("仅图片剪贴板会触发上传；文本、非 SSH 会话和无法识别目标的连接保持原有 Ctrl+V 行为。")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Divider()
            Toggle("自动映射 SSH 共享目录路径", isOn: $mapping.enabled)
            VStack(alignment: .leading, spacing: 6) {
                TextField("留空自动识别，或指定 SSH 主机名、IP（逗号分隔）", text: $mapping.hosts)
                    .sshImagePasteFieldBox()
                Text("本机目录 = 远端目录（每行一条）").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $mapping.rules)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 52)
                Text("留空时仅识别登录时运行 ensure-workspace 的 SSH 会话。拖放或 ⌘V 粘贴只转换路径，不上传文件。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .disabled(!mapping.enabled)

            if let validationMessage {
                Text(validationMessage).font(.system(size: 11)).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(validationMessage != nil)
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder
    private func labeled<Content: View>(_ label: String,
                                        @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
            content()
        }
    }

    private func save() {
        guard validationMessage == nil else { return }
        let directory = normalizedDirectory.isEmpty ? "/tmp" : normalizedDirectory
        onSave(.init(
            enabled: enabled,
            maxImageBytes: maxImageBytes,
            remoteBaseDirectory: directory,
            mapping: mapping))
    }
}

private extension View {
    func sshImagePasteFieldBox() -> some View {
        self
            .textFieldStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.18)))
    }
}
#endif

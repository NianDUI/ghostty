import Foundation
import Testing
@testable import Ghostty

struct SSHImagePasteSettingsTests {
    @Test func mapsOnlyMatchingSSHHostsAndDirectoryBoundaries() throws {
        let legacy = Data(#"{"enabled":true,"maxImageBytes":1234,"remoteBaseDirectory":"/tmp"}"#.utf8)
        let settings = try JSONDecoder().decode(SSHImagePasteSettings.self, from: legacy)
        #expect(settings.enabled && settings.mapping == nil)
        var mapping = SSHPathMapping(enabled: true, hosts: "vm, test.local")
        #expect(mapping.matches(destination: "dev@VM"))
        #expect(!mapping.matches(destination: "dev@vm.other"))
        let home = NSHomeDirectory()
        #expect(mapping.remotePath(home + "/Downloads") == "/Downloads")
        #expect(mapping.remotePath(home + "/WorkSpace/项目/a b") == "/WorkSpace/项目/a b")
        #expect(mapping.remotePath(home + "/WorkSpace2/a") == nil)
        #expect(mapping.remotePath(home + "/WorkSpace/../private") == nil)
        #expect(mapping.remotePath(home + "/WorkSpace/a\npwd") == nil)
        mapping.rules += "\n~/WorkSpace/项目 = /src"
        #expect(mapping.remotePath(home + "/WorkSpace/项目/a") == "/src/a")
        mapping.rules += "\n~/Downloads = /other"
        #expect(mapping.validationMessage != nil)
        mapping.enabled = false
        #expect(!mapping.matches(destination: "dev@vm"))
    }

    @Test func storeUsesDefaultsWhenNothingWasSaved() {
        let suite = "SSHImagePasteSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SSHImagePasteSettingsStore(defaults: defaults, key: "settings")
        #expect(store.load() == SSHImagePasteSettings())
    }

    @Test func storeRoundTripsSettings() {
        let suite = "SSHImagePasteSettingsTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = SSHImagePasteSettingsStore(defaults: defaults, key: "settings")
        let expected = SSHImagePasteSettings(
            enabled: true,
            maxImageBytes: 50 * 1024 * 1024,
            remoteBaseDirectory: "/var/tmp",
            mapping: SSHPathMapping(enabled: true, hosts: "vm"))
        store.save(expected)

        #expect(store.load() == expected)
    }

    @Test func remoteDirectoryMustBeAnAbsolutePath() {
        #expect(SSHImagePasteSettingsValidation.message(remoteBaseDirectory: "tmp") != nil)
        #expect(SSHImagePasteSettingsValidation.message(remoteBaseDirectory: "/tmp") == nil)
    }

    @Test func remotePathUsesSurfaceAndImageIdentifiers() {
        let surfaceID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let imageID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!

        #expect(SSHImagePastePath.remotePath(
            baseDirectory: "/tmp/",
            surfaceID: surfaceID,
            imageID: imageID
        ) == "/tmp/11111111-2222-3333-4444-555555555555/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.png")
    }

    @Test func extractsUploadArgumentsFromRunningSSH() {
        let command = "ssh -t -i /Users/test/.ssh/id_ed25519 dev@192.168.64.5 cd /work"
        let arguments = SSHImagePasteRunningSSH.uploadArguments(commandLine: command)

        #expect(arguments == [
            "-T",
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new",
            "-i", "/Users/test/.ssh/id_ed25519",
            "dev@192.168.64.5",
        ])
    }

    @Test func automaticMappingRequiresWorkspaceLogin() throws {
        let mapping = SSHPathMapping()
        let ssh = try #require(SSHImagePasteRunningSSH.connection(
            commandLine: "ssh -t dev@vm sudo -n /usr/local/sbin/ensure-workspace && cd /WorkSpace/IdeaProjects && exec bash -l"))
        #expect(mapping.matches(destination: ssh.destination, checksSharedMounts: ssh.checksSharedMounts))
        let plain = try #require(SSHImagePasteRunningSSH.connection(commandLine: "ssh dev@vm"))
        #expect(!mapping.matches(destination: plain.destination, checksSharedMounts: plain.checksSharedMounts))
        let limited = SSHPathMapping(hosts: "other")
        #expect(!limited.matches(destination: ssh.destination, checksSharedMounts: ssh.checksSharedMounts))
    }

    @Test func rejectsCommandsOtherThanSSH() {
        #expect(SSHImagePasteRunningSSH.uploadArguments(commandLine: "bash -l") == nil)
    }

    @Test func findsSSHBelowTrzszProcessWrappers() {
        let processes = """
          100     1 /usr/bin/login -flp test /bin/zsh
          101   100 /opt/homebrew/bin/trzsz -z -d /bin/zsh -l
          102   101 /bin/zsh -l
          103   102 ssh -t -i /Users/test/.ssh/id_ed25519 dev@192.168.64.5 cd /work
        """

        let arguments = SSHImagePasteRunningSSH.uploadArguments(
            processList: processes,
            rootPID: 100)
        #expect(arguments?.suffix(3) == [
            "-i", "/Users/test/.ssh/id_ed25519", "dev@192.168.64.5",
        ])
    }
}

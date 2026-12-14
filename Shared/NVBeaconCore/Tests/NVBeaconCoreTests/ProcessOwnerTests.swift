import Foundation
import Testing
@testable import NVBeaconCore

@Test func processOwnerPrefersTheServerSettingThenTheLoginUser() {
    #expect(ProcessOwner.username(override: " Alice ", sshTarget: "bob@gpu", sshConfigUser: "carol", localUsername: "dave") == "alice")
    #expect(ProcessOwner.username(override: "", sshTarget: "Bob@gpu", sshConfigUser: "carol", localUsername: "dave") == "bob")
    #expect(ProcessOwner.username(override: "  ", sshTarget: "gpu-alias", sshConfigUser: "Carol", localUsername: "dave") == "carol")
    #expect(ProcessOwner.username(override: "", sshTarget: "gpu-alias", sshConfigUser: nil, localUsername: "Dave") == "dave")
    // An empty user before "@" falls through to the next source.
    #expect(ProcessOwner.username(override: "", sshTarget: "@gpu", sshConfigUser: nil, localUsername: "dave") == "dave")
}

@Test func processOwnerIsUnknownWithoutATarget() {
    #expect(ProcessOwner.username(override: "", sshTarget: " ", sshConfigUser: nil, localUsername: "dave") == nil)
    #expect(ProcessOwner.username(override: "", sshTarget: "gpu", sshConfigUser: nil, localUsername: nil) == nil)
    // A name set for the server applies even before the target is filled in.
    #expect(ProcessOwner.username(override: "alice", sshTarget: "", sshConfigUser: nil, localUsername: "dave") == "alice")
}

@Test func backupKeepsTheProcessOwnerAndStaysReadableWithoutIt() throws {
    func entry(owner: String) -> ServerSettingsBackup.Entry {
        ServerSettingsBackup.Entry(
            name: "Fixture", sshTarget: "fixture", sshPort: "",
            sshIdentityFilePath: "", sshAuthenticationMode: .keyBased, sshConnectionReuseMode: .reuseWhenPossible,
            remoteCommand: RemoteMetricCommands.defaultGPUCommand, memoryCommand: RemoteMetricCommands.defaultMemoryCommand,
            processOwner: owner
        )
    }
    let withOwner = ServerSettingsBackup(servers: [entry(owner: " alice ")])
    let loaded = try ServerSettingsBackup.decode(withOwner.encoded())
    #expect(loaded.servers[0].processOwner == "alice")

    // Unset, the key is left out, so the file matches what older builds write.
    let withoutOwner = try ServerSettingsBackup(servers: [entry(owner: "")]).encoded()
    #expect(!String(decoding: withoutOwner, as: UTF8.self).contains("processOwner"))
    #expect(try ServerSettingsBackup.decode(withoutOwner).servers[0].processOwner == "")
}

import Foundation
import NVBeaconCore
import Testing
@testable import NVBeaconWindowsKit

@Test func settingsDecodeMissingFieldsAsMacOSDefaults() throws {
    let settings = try JSONDecoder().decode(WindowsSettings.self, from: Data(#"{"pollIntervalSeconds": 999, "popoverWidth": 10}"#.utf8))
    #expect(settings.busyDetectionMode == .activeProcess)
    #expect(settings.collectsHostInfo)
    let clamped = settings.sanitized()
    #expect(clamped.pollIntervalSeconds == 300)
    #expect(clamped.popoverWidth == 480)
}

/// The exact shape settings.js posts back (captured from the page), decoded the
/// way TrayApp does: JSONSerialization object → Data → WindowsSettings.
@Test func settingsPageApplyPayloadDecodes() throws {
    let payload = #"""
    {"type":"apply","settings":{"servers":[{"id":"A","name":"Lab GPU","sshTarget":"alice@gpu-a","sshPort":"","sshIdentityFilePath":"","sshAuthenticationMode":"keyBased","remoteCommand":"nvidia-smi","hostCommand":"host-default","isEnabled":true},{"id":"B","name":"","sshTarget":"lab-box","sshPort":"2222","sshIdentityFilePath":"C:\\Users\\me\\.ssh\\id_lab","sshAuthenticationMode":"passwordBased","remoteCommand":"custom","hostCommand":"host-default","isEnabled":false}],"pollIntervalSeconds":10,"busyDetectionMode":"memoryThreshold","busyMemoryThresholdMB":50,"busyUtilizationThresholdPercent":10,"collectsHostInfo":true,"collectsHostCPU":true,"collectsHostMemory":true,"showsNetworkUsage":true,"languagePreference":"system","appearanceMode":"system","popoverWidth":500,"closesPopoverOnOutsideClick":true}}
    """#
    let message = try #require(JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any])
    let data = try JSONSerialization.data(withJSONObject: try #require(message["settings"]))
    let settings = try JSONDecoder().decode(WindowsSettings.self, from: data)
    #expect(settings.servers.count == 2)
    #expect(settings.servers[1].sshIdentityFilePath == #"C:\Users\me\.ssh\id_lab"#)
    #expect(settings.servers[1].sshAuthenticationMode == .passwordBased)
    #expect(settings.busyDetectionMode == .memoryThreshold)
}

@Test func displayModeAndPopoverHeightSettings() throws {
    let defaults = WindowsSettings()
    #expect(defaults.displayMode == .popover && defaults.popoverHeightMode == .automatic && defaults.popoverHeight == 600)
    #expect(!defaults.windowAlwaysOnTop && defaults.windowFrame == nil)
    let json = #"{"displayMode":"window","windowAlwaysOnTop":true,"popoverHeightMode":"fixed","popoverHeight":5000,"windowFrame":{"x":-10,"y":20,"width":800,"height":900}}"#
    let settings = try JSONDecoder().decode(WindowsSettings.self, from: Data(json.utf8)).sanitized()
    #expect(settings.displayMode == .window && settings.windowAlwaysOnTop)
    #expect(settings.popoverHeightMode == .fixed && settings.popoverHeight == 1100)
    #expect(settings.windowFrame == WindowFrame(x: -10, y: 20, width: 800, height: 900))
}

@Test func settingsRoundTripAndMigrateServersText() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-settings-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("settings.json")
    let legacy = folder.appendingPathComponent("servers.txt")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // Not atomic: the temp-file rename can hit a sharing violation while antivirus scans it.
    try "gpu-a\n# comment\nbob@gpu-b\n".write(to: legacy, atomically: false, encoding: .utf8)

    var migrated = SettingsStore.load(from: file, legacyServerFile: legacy)
    #expect(migrated.servers.map(\.sshTarget) == ["gpu-a", "bob@gpu-b"])

    migrated.servers[0].sshPort = "2222"
    migrated.appearanceMode = .dark
    try SettingsStore.save(migrated, to: file)
    #expect(SettingsStore.load(from: file, legacyServerFile: legacy) == migrated)
}

@Test func unreadableSettingsAreKeptBeforeTheDefaultsAreUsed() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-settings-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("settings.json")
    let legacy = folder.appendingPathComponent("servers.txt")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #"{"servers": [{"id": "A", "sshTarget": "gpu-a""#.write(to: file, atomically: false, encoding: .utf8)
    try "gpu-legacy\n".write(to: legacy, atomically: false, encoding: .utf8)

    let loaded = SettingsStore.loadResult(from: file, legacyServerFile: legacy)
    #expect(loaded.unreadable)
    #expect(loaded.settings == WindowsSettings(), "a damaged file is not mistaken for a first run")
    let copy = try #require(loaded.preservedCopy)
    #expect(try Data(contentsOf: copy) == Data(contentsOf: file))
    #expect(!SettingsStore.loadResult(from: folder.appendingPathComponent("missing.json"), legacyServerFile: legacy).unreadable)
}

@Test func pollableRequiresEnabledServerWithTarget() {
    #expect(ServerSettings(sshTarget: "gpu").isPollable)
    #expect(!ServerSettings(sshTarget: "gpu", isEnabled: false).isPollable)
    #expect(ServerSettings(sshTarget: "gpu", sshAuthenticationMode: .passwordBased).isPollable)
    #expect(!ServerSettings(sshTarget: " ").isPollable)
    #expect(ServerSettings(sshTarget: "gpu", sshPort: "70000").resolvedPort == nil)
    #expect(ServerSettings(sshTarget: "gpu", remoteCommand: "  ").resolvedRemoteCommand == RemoteMetricCommands.defaultGPUCommand)
    #expect(ServerSettings(name: "", sshTarget: "alice@gpu").displayName == "alice@gpu")
}

@Test func backupExportsAndImportsDisabledServers() throws {
    var settings = WindowsSettings()
    settings.servers = [ServerSettings(name: "Lab", sshTarget: "lab", sshPort: "22"), ServerSettings(sshTarget: "")]
    let data = try settings.backup().encoded()
    let backup = try ServerSettingsBackup.decode(data)
    #expect(backup.servers.count == 1)

    var other = WindowsSettings()
    other.servers = [ServerSettings(sshTarget: "existing")]
    other.importServers(from: backup)
    #expect(other.servers.map(\.sshTarget) == ["existing", "lab"])
    #expect(other.servers[1].isEnabled == false)
    #expect(other.servers[1].sshPort == "22")
}

@Test func sshConfigListsConcreteHosts() {
    let config = """
    Host *
      ServerAliveInterval 30
    Host gpu-a gpu-b
      HostName 10.0.0.5
      User alice
    Host gpu-a
      Port 2222
      IdentityFile "~/.ssh/id_lab"
    Host !bastion *.internal
      User nobody
    Match host gpu-b
      Port 9
    """
    let hosts = SSHConfigHosts.parse(config)
    #expect(hosts.map(\.alias) == ["gpu-a", "gpu-b"])
    #expect(hosts[0].hostName == "10.0.0.5")
    #expect(hosts[0].port == "2222")
    #expect(hosts[0].identityFile == "~/.ssh/id_lab")
    #expect(hosts[1].port == nil)
}

@Test func loginUserDetectionMatchesMacOS() {
    let hosts = [SSHConfigHost(alias: "lab", hostName: "10.0.0.5", user: "Alice")]
    func detect(_ target: String) -> String? {
        ServerMonitor.detectedSSHUsername(for: ServerSettings(sshTarget: target), sshConfigHosts: hosts, localUsername: "Gamjo")
    }
    #expect(detect("bob@gpu") == "bob")
    #expect(detect("lab") == "alice")
    #expect(detect("other") == "gamjo")
    #expect(detect("") == nil)
}

@Test func newAlertAndShortcutSettingsDefaultOffAndRefuseReservedKeys() throws {
    let empty = try JSONDecoder().decode(WindowsSettings.self, from: Data("{}".utf8))
    #expect(!empty.alertsServerConnection)
    #expect(empty.connectionAlertDelayMinutes == 3)
    #expect(empty.globalShortcut == nil)

    // The page sends modifier bits and a virtual-key code.
    let json = #"{"globalShortcut": {"keyCode": 71, "modifiers": 5, "key": "G"}, "connectionAlertDelayMinutes": 0}"#
    let saved = try JSONDecoder().decode(WindowsSettings.self, from: Data(json.utf8)).sanitized()
    #expect(saved.globalShortcut == GlobalShortcut(keyCode: 71, modifiers: [.control, .shift], key: "G"))
    #expect(saved.connectionAlertDelayMinutes == 1)

    var altGraph = WindowsSettings()
    altGraph.globalShortcut = GlobalShortcut(keyCode: 71, modifiers: [.control, .option], key: "G")
    #expect(altGraph.sanitized().globalShortcut == nil)
}

@Test func processOwnerOverridesTheLoginUser() throws {
    let hosts = [SSHConfigHost(alias: "lab", hostName: "10.0.0.5", user: "Alice")]
    let lab = ServerSettings(sshTarget: "lab", processOwner: " Carol ")
    #expect(ServerMonitor.detectedSSHUsername(for: lab, sshConfigHosts: hosts, localUsername: "Gamjo") == "carol")
    let demo = ServerSettings(sshTarget: "demo:a100", processOwner: "bob")
    #expect(ServerMonitor.detectedSSHUsername(for: demo, sshConfigHosts: [], localUsername: nil) == "bob")

    // Saved settings and backups keep it; older files without it load as empty.
    let saved = try JSONDecoder().decode(ServerSettings.self, from: JSONEncoder().encode(lab))
    #expect(saved.processOwner == " Carol ")
    let old = try JSONDecoder().decode(ServerSettings.self, from: Data(#"{"sshTarget":"lab"}"#.utf8))
    #expect(old.processOwner == "")
    var settings = WindowsSettings()
    settings.servers = [lab]
    var imported = WindowsSettings()
    imported.importServers(from: try ServerSettingsBackup.decode(settings.backup().encoded()))
    #expect(imported.servers.first?.processOwner == "Carol")
}

@Test func processDetailsMergeIntoTheCurrentListOnly() async throws {
    var settings = WindowsSettings()
    settings.servers = [ServerSettings(sshTarget: "demo:a100")]
    let monitor = ServerMonitor(servers: settings.servers, interval: .seconds(60), highlightsMyProcesses: true) {}
    await monitor.pollAll()
    let state = try #require(monitor.snapshot.first)
    #expect(state.detectedSSHUsername == "alice")
    #expect(state.detectedSSHUserID == 1001)
    let busy = try #require(state.snapshot?.gpus.first { !$0.processes.isEmpty })
    #expect(busy.processes.allSatisfy { state.isCurrentUserProcess($0) == ($0.user == "alice") })

    monitor.loadProcessDetails(serverID: state.id, gpuIndex: busy.index)
    for _ in 0..<50 where !(monitor.snapshot.first?.loadingDetailGPUs.isEmpty ?? true) {
        try await Task.sleep(for: .milliseconds(50))
    }
    let after = try #require(monitor.snapshot.first?.snapshot?.gpus.first { $0.index == busy.index })
    #expect(after.processes.allSatisfy { $0.commandLine?.contains("--seed") == true })
    #expect(after.processes.map(\.pid) == busy.processes.map(\.pid))
}

@Test func psCommandsAreTheMacOSText() {
    #expect(ServerMonitor.detailedPSLookupCommand(pids: [12, 7]) == #"ps -o pid= -o uid= -o user= -o args= -p "12,7" 2>/dev/null || true"#)
    #expect(ServerMonitor.remoteUIDLookupCommand(username: "o'neil") == #"id -u -- 'o'\''neil'"#)
}

@Test func transportPassesPortAndIdentityFile() {
    let arguments = SSHTransport.arguments(target: "gpu", port: 2222, identityFile: #"C:\keys\id_ed25519"#, remoteCommand: "true")
    let target = arguments.firstIndex(of: "gpu")!
    #expect(Array(arguments[(target - 4)..<target]) == ["-i", #"C:\keys\id_ed25519"#, "-p", "2222"])
}

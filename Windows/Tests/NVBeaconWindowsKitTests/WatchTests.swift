import Foundation
import NVBeaconCore
import Testing
@testable import NVBeaconWindowsKit

private func gpu(_ index: Int, util: Int, memory: Int, processes: [GPUProcessReading] = []) -> GPUReading {
    GPUReading(index: index, name: "Fixture", uuid: "GPU-\(index)", utilization: util, memoryUsedMB: memory,
               memoryTotalMB: 1000, temperatureCelsius: 40, processes: processes)
}

private func process(_ pid: Int, gpu index: Int = 0) -> GPUProcessReading {
    GPUProcessReading(gpuUUID: "GPU-\(index)", pid: pid, processName: "python", usedGPUMemoryMB: 100,
                      user: "alice", commandLine: "python train.py")
}

/// Answers the ps lookup with the given running pids.
private struct PSFixture: RemoteCommandExecuting {
    let running: [Int]
    func execute(_ command: String) async throws -> RemoteCommandOutput {
        #expect(command.hasPrefix(#"ps -o pid= -o user= -o args= -p ""#))
        let lines = running.map { "\($0) alice python train.py" }
        return RemoteCommandOutput(standardOutput: lines.joined(separator: "\n"), standardError: "", exitStatus: 0)
    }
}

@Test func idleWatchNotifiesOncePerIdleStretch() async {
    let store = WatchStore(fileURL: nil)
    let server = ServerSettings(name: "Lab", sshTarget: "lab")
    var settings = WindowsSettings()
    settings.idleNotificationSeconds = 60
    let transport = AnyRemoteCommandExecutor(PSFixture(running: []))
    let start = Date(timeIntervalSince1970: 1_000)

    #expect(store.toggleIdleWatch(gpu: gpu(0, util: 50, memory: 500), server: server, snapshotTakenAt: start,
                                  idleSeconds: 60, memoryThresholdMB: 50))
    func poll(_ offset: TimeInterval, util: Int, memory: Int) async -> [PendingNotification] {
        await store.evaluate(snapshot: GPUSnapshot(takenAt: start.addingTimeInterval(offset), gpus: [gpu(0, util: util, memory: memory)]),
                             server: server, settings: settings, language: .english, transport: transport)
    }
    #expect(await poll(10, util: 0, memory: 10).isEmpty)        // idle starts
    #expect(await poll(40, util: 0, memory: 10).isEmpty)        // 30 s idle
    let alert = await poll(75, util: 0, memory: 10)              // 65 s idle
    #expect(alert == [PendingNotification(title: "GPU 0 is idle", body: "Lab · Fixture · Idle 65s · Mem 10 MB")])
    #expect(await poll(200, util: 0, memory: 10).isEmpty)       // same stretch: once
    #expect(await poll(210, util: 30, memory: 10).isEmpty)      // busy again resets
    #expect(await poll(220, util: 0, memory: 10).isEmpty)
    #expect(await poll(290, util: 0, memory: 10).count == 1)    // new stretch alerts again
    #expect(store.recentHistory(now: start.addingTimeInterval(300)).filter { $0.kind == .idleNotificationScheduled }.count == 2)
}

@Test func idleTimingRestartsAfterASampleGapOrWake() async {
    let store = WatchStore(fileURL: nil)
    let server = ServerSettings(name: "Lab", sshTarget: "lab")
    var settings = WindowsSettings()
    settings.idleNotificationSeconds = 60
    settings.pollIntervalSeconds = 10   // gap limit: max(120, 30) = 120 s
    let transport = AnyRemoteCommandExecutor(PSFixture(running: []))
    let start = Date(timeIntervalSince1970: 1_000)
    store.toggleIdleWatch(gpu: gpu(0, util: 50, memory: 500), server: server, snapshotTakenAt: start, idleSeconds: 60, memoryThresholdMB: 50)
    func poll(_ offset: TimeInterval) async -> Int {
        await store.evaluate(snapshot: GPUSnapshot(takenAt: start.addingTimeInterval(offset), gpus: [gpu(0, util: 0, memory: 10)]),
                             server: server, settings: settings, language: .english, transport: transport).count
    }
    #expect(await poll(10) == 0)
    #expect(await poll(40) == 0)
    #expect(await poll(200) == 0, "a 160 s gap restarts the idle time instead of alerting at 190 s")
    #expect(await poll(230) == 0)
    #expect(await poll(265) == 1, "65 s after the gap")
    store.restartIdleTiming()
    #expect(await poll(275) == 0, "after waking, an alert already sent for the stretch is not repeated")
    #expect(WatchStore.idleSampleGap(pollInterval: 60) == 180)
}

@Test func exitWatchConfirmsWithPSAndRemovesItself() async {
    let store = WatchStore(fileURL: nil)
    let server = ServerSettings(name: "Lab", sshTarget: "lab")
    let settings = WindowsSettings()
    let watched = process(42)
    #expect(store.toggleExitWatch(process: watched, gpu: gpu(0, util: 90, memory: 500, processes: [watched]), server: server))
    #expect(store.isWatching(watched, on: server))

    // Gone from nvidia-smi but ps still shows it (e.g. between samples): no alert.
    let stillRunning = await store.evaluate(snapshot: GPUSnapshot(takenAt: Date(), gpus: [gpu(0, util: 0, memory: 0)]), server: server,
                                            settings: settings, language: InterfaceLanguage(code: "ko"), transport: AnyRemoteCommandExecutor(PSFixture(running: [42])))
    #expect(stillRunning.isEmpty)
    #expect(store.processWatches.count == 1)

    let exited = await store.evaluate(snapshot: GPUSnapshot(takenAt: Date(), gpus: [gpu(0, util: 0, memory: 0)]), server: server,
                                      settings: settings, language: InterfaceLanguage(code: "ko"), transport: AnyRemoteCommandExecutor(PSFixture(running: [])))
    #expect(exited == [PendingNotification(title: "python 종료", body: "Lab · GPU 0 · PID 42 · alice")])
    #expect(store.processWatches.isEmpty)
}

@Test func watchesBelongToTheConnectionAndPersist() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-watches-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let server = ServerSettings(sshTarget: "lab", sshPort: "22")
    let store = WatchStore(fileURL: file)
    store.toggleIdleWatch(gpu: gpu(1, util: 0, memory: 0), server: server, snapshotTakenAt: nil, idleSeconds: 300, memoryThresholdMB: 50)
    #expect(!store.isWatchingIdle(gpu(1, util: 0, memory: 0), on: ServerSettings(sshTarget: "lab", sshPort: "2222")))

    let reloaded = WatchStore(fileURL: file)
    #expect(reloaded.isWatchingIdle(gpu(1, util: 0, memory: 0), on: server))
    #expect(reloaded.recentHistory().first?.kind == .idleWatchAdded)
    reloaded.removeWatch(id: reloaded.idleWatches[0].id)
    #expect(reloaded.idleWatches.isEmpty)
}

@Test func writesFromServersPolledAtOnceKeepEveryChange() {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-watches-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let store = WatchStore(fileURL: file)
    DispatchQueue.concurrentPerform(iterations: 100) { _ in
        store.record(NotificationHistoryEntry(kind: .idleNotificationScheduled))
    }
    #expect(WatchStore(fileURL: file).recentHistory().count == 100)
}

@Test func aPollThatChangesNothingDoesNotRewriteTheFile() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-watches-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: file) }
    let server = ServerSettings(name: "Lab", sshTarget: "lab")
    let store = WatchStore(fileURL: file)
    store.toggleIdleWatch(gpu: gpu(0, util: 50, memory: 500), server: server, snapshotTakenAt: nil, idleSeconds: 60, memoryThresholdMB: 50)
    try FileManager.default.removeItem(at: file)

    _ = await store.evaluate(snapshot: GPUSnapshot(takenAt: Date(), gpus: [gpu(0, util: 50, memory: 500)]), server: server,
                             settings: WindowsSettings(), language: .english, transport: AnyRemoteCommandExecutor(PSFixture(running: [])))
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func anUnreadableFileIsKeptBeforeItIsReplaced() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("nvbeacon-watches-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("watches.json")
    try Data("{ not json".utf8).write(to: file)

    let store = WatchStore(fileURL: file)
    #expect(store.idleWatches.isEmpty)
    let copy = try #require(store.preservedCopy)
    #expect(copy.lastPathComponent.hasPrefix("watches-unreadable-"))
    #expect(try Data(contentsOf: copy) == Data("{ not json".utf8))
    store.toggleIdleWatch(gpu: gpu(0, util: 0, memory: 0), server: ServerSettings(sshTarget: "lab"), snapshotTakenAt: nil,
                          idleSeconds: 60, memoryThresholdMB: 50)
    #expect(WatchStore(fileURL: file).idleWatches.count == 1)
    #expect(FileManager.default.fileExists(atPath: copy.path))
}

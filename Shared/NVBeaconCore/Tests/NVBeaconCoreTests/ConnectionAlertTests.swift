import Foundation
import Testing
@testable import NVBeaconCore

private let start = Date(timeIntervalSince1970: 1_000_000)
private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

@Test func sshFailuresCountAsUnreachableOnlyForConnectionProblems() {
    #expect(PollOutcome.failure(exitStatus: 255, message: "ssh: connect to host gpu port 22: Operation timed out") == .unreachable)
    #expect(PollOutcome.failure(exitStatus: 255, message: "ssh: Could not resolve hostname gpu: nodename nor servname provided") == .unreachable)
    #expect(PollOutcome.failure(exitStatus: 255, message: "The SSH connection was closed.") == .unreachable)
    #expect(PollOutcome.failure(exitStatus: 255, message: "user@gpu: Permission denied (publickey,password).") == .failedOtherwise)
    #expect(PollOutcome.failure(exitStatus: 255, message: "Host key verification failed.") == .failedOtherwise)
    #expect(PollOutcome.failure(exitStatus: 127, message: "nvidia-smi: command not found") == .failedOtherwise)
}

@Test func disconnectWaitsForTheDelayAndReconnectReportsTheDowntime() throws {
    var tracker = ConnectionAlertTracker(alertDelay: 180)
    let result1 = tracker.record(.reachable, serverID: "a", at: at(0))
    #expect(!result1)
    let result2 = tracker.record(.unreachable, serverID: "a", at: at(10))
    #expect(!result2)
    let result3 = tracker.record(.unreachable, serverID: "a", at: at(100))
    #expect(!result3)
    let result4 = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(100))
    #expect(result4 == nil)
    let result5 = tracker.record(.unreachable, serverID: "a", at: at(190))
    #expect(result5)
    let result6 = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(210))
    let down = try #require(result6)
    #expect(down.disconnected == ["a"])
    #expect(!down.everyServerUnreachable)

    // Still down: no second alert.
    let result7 = tracker.record(.unreachable, serverID: "a", at: at(400))
    #expect(!result7)
    let result8 = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(400))
    #expect(result8 == nil)

    let result9 = tracker.record(.reachable, serverID: "a", at: at(610))
    #expect(result9)
    let result10 = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(630))
    let up = try #require(result10)
    #expect(up.reconnected == [.init(serverID: "a", downtime: 600)])
}

@Test func oneFailedRefreshNeverAlertsEvenWithAShortDelay() {
    var tracker = ConnectionAlertTracker(alertDelay: 0)
    let result11 = tracker.record(.unreachable, serverID: "a", at: at(0))
    #expect(!result11)
    let result12 = tracker.record(.unreachable, serverID: "a", at: at(10))
    #expect(result12)
}

@Test func aDisconnectThatRecoversBeforeItIsSentIsDropped() {
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    tracker.record(.unreachable, serverID: "a", at: at(0))
    tracker.record(.unreachable, serverID: "a", at: at(60))
    tracker.record(.reachable, serverID: "a", at: at(70))
    let result13 = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(80))
    #expect(result13 == nil)
}

@Test func otherFailuresAndWakingEndTheFailureStretch() {
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    tracker.record(.unreachable, serverID: "a", at: at(0))
    tracker.record(.failedOtherwise, serverID: "a", at: at(30))
    let result14 = tracker.record(.unreachable, serverID: "a", at: at(70))
    #expect(!result14)

    tracker.systemWoke()
    let result15 = tracker.record(.unreachable, serverID: "a", at: at(100))
    #expect(!result15)
    let result16 = tracker.record(.unreachable, serverID: "a", at: at(160))
    #expect(result16)
}

@Test func aFlappingServerAlertsAtMostOncePerSpacing() throws {
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    tracker.record(.unreachable, serverID: "a", at: at(0))
    tracker.record(.unreachable, serverID: "a", at: at(60))
    _ = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(80))
    tracker.record(.reachable, serverID: "a", at: at(100))
    _ = tracker.takeBatch(monitoredServerIDs: ["a"], at: at(120))

    // Down again soon after: held back until the spacing has passed.
    tracker.record(.unreachable, serverID: "a", at: at(200))
    let result17 = tracker.record(.unreachable, serverID: "a", at: at(300))
    #expect(!result17)
    let result18 = tracker.record(.unreachable, serverID: "a", at: at(80 + ConnectionAlertTracker.minimumAlertSpacing))
    #expect(result18)
}

@Test func everyServerDownBecomesOneAlert() throws {
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    for id in ["a", "b", "c"] { tracker.record(.unreachable, serverID: id, at: at(0)) }
    tracker.record(.unreachable, serverID: "a", at: at(60))
    tracker.record(.unreachable, serverID: "b", at: at(61))
    let result19 = tracker.takeBatch(monitoredServerIDs: ["a", "b", "c"], at: at(80))
    let batch = try #require(result19)
    #expect(batch.everyServerUnreachable)
    #expect(Set(batch.disconnected) == ["a", "b", "c"])

    // "c" was covered by that alert, so it does not alert again on its own.
    let result20 = tracker.record(.unreachable, serverID: "c", at: at(90))
    #expect(!result20)
    tracker.record(.reachable, serverID: "c", at: at(120))
    let result21 = tracker.takeBatch(monitoredServerIDs: ["a", "b", "c"], at: at(140))
    let back = try #require(result21)
    #expect(back.reconnected == [.init(serverID: "c", downtime: 120)])
}

@Test func removedServersAreForgotten() {
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    tracker.record(.unreachable, serverID: "a", at: at(0))
    tracker.record(.unreachable, serverID: "a", at: at(60))
    tracker.keepOnly(serverIDs: [])
    let result22 = tracker.takeBatch(monitoredServerIDs: [], at: at(80))
    #expect(result22 == nil)
}

@Test func connectionAlertTextReadsAsOneNotificationPerDirection() throws {
    let translations = Translations(files: [
        "ko": .init(name: "한국어", strings: ["%@ reconnected": "%@ 다시 연결됨", "Back after %@.": "%@ 만에 다시 연결되었습니다.", "%@m": "%@분"]),
    ])
    var tracker = ConnectionAlertTracker(alertDelay: 60)
    tracker.record(.unreachable, serverID: "a", at: at(0))
    tracker.record(.unreachable, serverID: "a", at: at(60))
    tracker.record(.reachable, serverID: "b", at: at(0))
    let downBatch = tracker.takeBatch(monitoredServerIDs: ["a", "b"], at: at(80))
    let down = try #require(downBatch)
    let names = ["a": "Lab A", "b": "Lab B"]
    let alerts = ConnectionAlertText.messages(for: down, names: names, errors: ["a": "Connection timed out"],
                                              translations: translations, language: "en")
    #expect(alerts == [ConnectionAlertMessage(title: "Lab A disconnected", body: "Connection timed out")])

    tracker.record(.reachable, serverID: "a", at: at(900))
    let upBatch = tracker.takeBatch(monitoredServerIDs: ["a", "b"], at: at(920))
    let up = try #require(upBatch)
    let korean = ConnectionAlertText.messages(for: up, names: names, errors: [:], translations: translations, language: "ko")
    #expect(korean == [ConnectionAlertMessage(title: "Lab A 다시 연결됨", body: "15분 만에 다시 연결되었습니다.")])
    #expect(ConnectionAlertText.reconnectDetail(downtime: 900, translations: translations, language: "en") == "after 15m")
    #expect(ConnectionAlertText.duration(7_500, translations: translations, language: "en") == "2h 5m")
}

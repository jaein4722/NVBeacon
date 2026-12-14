import Foundation

/// How one refresh of a server ended, as far as connection alerts care.
public enum PollOutcome: Equatable, Sendable {
    /// The server answered with readings.
    case reachable
    /// The server could not be reached: a timeout, or ssh failing to connect.
    case unreachable
    /// Any other failure: rejected credentials, a host key problem, a failing
    /// query command. The server answered, so it does not count as a disconnect.
    case failedOtherwise

    /// ssh exits with 255 for its own errors. Those count as unreachable unless
    /// they are about credentials, host keys or configuration, which the user has
    /// to fix and the popover already shows. Remote command failures use other
    /// statuses, so they never count.
    public static func failure(exitStatus: Int32, message: String) -> PollOutcome {
        guard exitStatus == 255 else { return .failedOtherwise }
        let text = message.lowercased()
        let configurationProblems = [
            "permission denied", "too many authentication failures", "host key verification failed",
            "remote host identification has changed", "unable to negotiate", "bad configuration option",
            "bad owner or permissions", "no such identity",
        ]
        return configurationProblems.contains { text.contains($0) } ? .failedOtherwise : .unreachable
    }
}

/// One notification's worth of connection changes, in the order they happened.
public struct ConnectionAlertBatch: Equatable, Sendable {
    public struct Reconnection: Equatable, Sendable {
        public let serverID: String
        /// From the first failed refresh to the first successful one.
        public let downtime: TimeInterval
    }

    public var disconnected: [String] = []
    public var reconnected: [Reconnection] = []
    /// Every monitored server (two or more) is unreachable, which points at the
    /// local network or VPN rather than the servers.
    public var everyServerUnreachable = false
}

/// Decides when a server's connection alerts go out. It holds no timers and runs
/// no commands: the app feeds it the result of each refresh it already makes.
///
/// - A server is reported disconnected once refreshes have failed to reach it for
///   `alertDelay`, over at least two refreshes, and reconnected on the next success.
/// - A server reports at most one disconnect per `minimumAlertSpacing`, so a flapping
///   connection cannot flood the notification center.
/// - Changes are held for `batchWindow` and sent together; a disconnect that recovers
///   within that window is dropped.
/// - After waking from sleep, failure stretches start over.
public struct ConnectionAlertTracker: Sendable {
    public static let batchWindow: TimeInterval = 20
    public static let minimumAlertSpacing: TimeInterval = 30 * 60
    public static let defaultAlertDelayMinutes = 3
    public static let alertDelayMinutesRange = 1...60

    public var alertDelay: TimeInterval

    private struct Track: Sendable {
        var failingSince: Date?
        var failures = 0
        /// Set once a disconnect is queued or sent, until the server answers again.
        var outageStart: Date?
        var lastAlertAt: Date?
    }

    private enum Change: Equatable, Sendable {
        case disconnected(String)
        case reconnected(String, TimeInterval)
    }

    private var tracks: [String: Track] = [:]
    private var pending: [Change] = []

    public init(alertDelay: TimeInterval = TimeInterval(defaultAlertDelayMinutes * 60)) {
        self.alertDelay = alertDelay
    }

    /// Records one refresh. Returns true when the first change of a new batch was
    /// queued: the caller then calls `takeBatch` after `batchWindow`.
    @discardableResult
    public mutating func record(_ outcome: PollOutcome, serverID: String, at now: Date = Date()) -> Bool {
        let wasEmpty = pending.isEmpty
        var track = tracks[serverID] ?? Track()
        switch outcome {
        case .reachable:
            track.failures = 0
            track.failingSince = nil
            if let start = track.outageStart {
                track.outageStart = nil
                if let index = pending.firstIndex(of: .disconnected(serverID)) {
                    pending.remove(at: index)   // never sent, so nothing to take back
                } else {
                    pending.append(.reconnected(serverID, now.timeIntervalSince(start)))
                }
            }
        case .unreachable:
            track.failures += 1
            let since = track.failingSince ?? now
            track.failingSince = since
            let spaced = track.lastAlertAt.map { now.timeIntervalSince($0) >= Self.minimumAlertSpacing } ?? true
            if track.outageStart == nil, track.failures >= 2, now.timeIntervalSince(since) >= alertDelay, spaced {
                track.outageStart = since
                pending.append(.disconnected(serverID))
            }
        case .failedOtherwise:
            // The server answered, so a stretch of unreachable refreshes ends here.
            track.failures = 0
            track.failingSince = nil
        }
        tracks[serverID] = track
        return wasEmpty && !pending.isEmpty
    }

    /// Time asleep was not observed, so failure stretches start over. A disconnect
    /// already reported still gets its reconnect alert.
    public mutating func systemWoke() {
        for id in tracks.keys {
            tracks[id]?.failures = 0
            tracks[id]?.failingSince = nil
        }
    }

    /// Forgets servers that were removed, disabled or turned into another connection.
    public mutating func keepOnly(serverIDs: Set<String>) {
        tracks = tracks.filter { serverIDs.contains($0.key) }
        pending.removeAll { change in
            switch change {
            case .disconnected(let id), .reconnected(let id, _):
                return !serverIDs.contains(id)
            }
        }
    }

    /// The queued changes, or nil when none are left. `monitoredServerIDs` are the
    /// servers being refreshed now, used to tell when every one of them is down.
    public mutating func takeBatch(monitoredServerIDs: Set<String>, at now: Date = Date()) -> ConnectionAlertBatch? {
        guard !pending.isEmpty else { return nil }
        var batch = ConnectionAlertBatch()
        for change in pending {
            switch change {
            case .disconnected(let id):
                batch.disconnected.append(id)
            case .reconnected(let id, let downtime):
                batch.reconnected.append(.init(serverID: id, downtime: downtime))
            }
        }
        pending = []

        if !batch.disconnected.isEmpty, monitoredServerIDs.count >= 2,
           monitoredServerIDs.allSatisfy({ (tracks[$0]?.failures ?? 0) > 0 }) {
            batch.everyServerUnreachable = true
            // The one alert covers the servers that have not crossed the delay yet.
            for id in monitoredServerIDs.sorted() where tracks[id]?.outageStart == nil {
                guard var track = tracks[id] else { continue }
                track.outageStart = track.failingSince ?? now
                tracks[id] = track
                batch.disconnected.append(id)
            }
        }
        for id in batch.disconnected { tracks[id]?.lastAlertAt = now }
        return batch
    }
}

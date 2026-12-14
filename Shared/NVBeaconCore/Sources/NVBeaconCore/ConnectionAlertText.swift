import Foundation

/// One notification for server connection changes.
public struct ConnectionAlertMessage: Equatable, Sendable {
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }
}

/// The wording of server connection alerts, shared by the macOS app and the Windows client.
public enum ConnectionAlertText {
    /// At most two notifications for a batch: one for disconnects, one for reconnects.
    public static func messages(for batch: ConnectionAlertBatch, names: [String: String], errors: [String: String],
                                translations: Translations, language: String) -> [ConnectionAlertMessage] {
        func text(_ key: String, _ arguments: Any...) -> String {
            translations.text(key, language: language, arguments: arguments.map { String(describing: $0) })
        }
        func name(_ id: String) -> String { names[id] ?? id }
        var result: [ConnectionAlertMessage] = []

        if batch.everyServerUnreachable {
            result.append(ConnectionAlertMessage(
                title: text("Servers unreachable"),
                body: text("Every server stopped responding. Check your network or VPN.")))
        } else if batch.disconnected.count == 1, let id = batch.disconnected.first {
            result.append(ConnectionAlertMessage(
                title: text("%@ disconnected", name(id)),
                body: errors[id] ?? text("The server is not responding.")))
        } else if !batch.disconnected.isEmpty {
            result.append(ConnectionAlertMessage(
                title: text("%@ servers disconnected", batch.disconnected.count),
                body: batch.disconnected.map(name).joined(separator: ", ")))
        }

        if batch.reconnected.count == 1, let back = batch.reconnected.first {
            result.append(ConnectionAlertMessage(
                title: text("%@ reconnected", name(back.serverID)),
                body: text("Back after %@.", duration(back.downtime, translations: translations, language: language))))
        } else if !batch.reconnected.isEmpty {
            result.append(ConnectionAlertMessage(
                title: text("%@ servers reconnected", batch.reconnected.count),
                body: batch.reconnected.map { name($0.serverID) }.joined(separator: ", ")))
        }
        return result
    }

    /// The detail of a reconnect in the notification history, such as "after 15m".
    public static func reconnectDetail(downtime: TimeInterval, translations: Translations, language: String) -> String {
        translations.text("after %@", language: language,
                          arguments: [duration(downtime, translations: translations, language: language)])
    }

    /// "45s", "14m", "2h 5m", as the popover writes ages.
    public static func duration(_ seconds: TimeInterval, translations: Translations, language: String) -> String {
        let seconds = max(Int(seconds), 0)
        if seconds < 60 { return translations.text("%@s", language: language, arguments: ["\(seconds)"]) }
        if seconds < 3_600 { return translations.text("%@m", language: language, arguments: ["\(seconds / 60)"]) }
        return translations.text("%@h %@m", language: language, arguments: ["\(seconds / 3_600)", "\(seconds % 3_600 / 60)"])
    }
}

import Foundation

/// Whose processes count as "mine" on a server.
public enum ProcessOwner {
    /// The per-server name when one is set. Otherwise the SSH login user: `user@` in the
    /// target, then the alias's `User` in the ssh config, then the local account name,
    /// which OpenSSH also uses when nothing else is set. Lowercased; nil when unknown.
    public static func username(
        override: String,
        sshTarget: String,
        sshConfigUser: String?,
        localUsername: String?
    ) -> String? {
        if let name = normalized(override) { return name }
        let target = sshTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        if target.contains("@"), let name = normalized(target.components(separatedBy: "@").first) {
            return name
        }
        if let name = normalized(sshConfigUser) { return name }
        guard !target.isEmpty else { return nil }
        return normalized(localUsername)
    }

    /// Trimmed and lowercased, or nil when empty.
    public static func normalized(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }
}

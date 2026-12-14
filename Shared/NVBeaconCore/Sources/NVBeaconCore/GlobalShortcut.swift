import Foundation

/// Modifier keys of a global shortcut, named the same on every client.
public struct ShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let control = Self(rawValue: 1 << 0)
    /// Option on macOS, Alt on Windows.
    public static let option = Self(rawValue: 1 << 1)
    public static let shift = Self(rawValue: 1 << 2)
    /// Command on macOS, the Windows key on Windows.
    public static let command = Self(rawValue: 1 << 3)

    public var count: Int { rawValue.nonzeroBitCount }
}

/// The shortcut that opens or closes NVBeacon from any app. `keyCode` is the
/// platform's own key number (a macOS virtual key code or a Windows virtual-key
/// code); `key` is the label it showed when it was recorded, such as "G" or "F5".
public struct GlobalShortcut: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var modifiers: ShortcutModifiers
    public var key: String

    public init(keyCode: UInt32, modifiers: ShortcutModifiers, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    /// "⌃⌥⇧⌘G" on macOS (Apple's modifier order), "Ctrl+Alt+Shift+G" on Windows.
    public func displayString(macOS: Bool) -> String {
        if macOS {
            let symbols: [(ShortcutModifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            return symbols.filter { modifiers.contains($0.0) }.map(\.1).joined() + key
        }
        let names: [(ShortcutModifiers, String)] = [(.control, "Ctrl"), (.option, "Alt"), (.shift, "Shift"), (.command, "Win")]
        return (names.filter { modifiers.contains($0.0) }.map(\.1) + [key]).joined(separator: "+")
    }

    /// Why a combination is refused before it is registered, or nil when it is fine.
    /// Two modifiers including Command or Control keep it clear of the shortcuts
    /// apps use while they are in front.
    public static func problem(with modifiers: ShortcutModifiers, windows: Bool) -> Problem? {
        if windows, modifiers.contains(.command) { return .windowsKeyReserved }
        if modifiers.isDisjoint(with: [.command, .control]) { return .needsCommandOrControl }
        if modifiers.count < 2 { return .needsTwoModifiers }
        // Ctrl+Alt is AltGr, which types characters on many keyboard layouts.
        if windows, modifiers == [.control, .option] { return .altGraph }
        return nil
    }

    public enum Problem: Equatable, Sendable {
        case needsCommandOrControl
        case needsTwoModifiers
        /// Microsoft reserves Windows key combinations for Windows.
        case windowsKeyReserved
        case altGraph
    }
}

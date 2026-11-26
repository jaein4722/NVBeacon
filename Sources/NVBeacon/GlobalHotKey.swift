import AppKit
import Carbon.HIToolbox

/// The shortcut that opens NVBeacon from any app, registered with Carbon's
/// `RegisterEventHotKey`: it needs no Accessibility permission, and macOS delivers
/// only that one key combination, so nothing watches the keyboard in the background.
@MainActor
final class GlobalHotKey {
    nonisolated private static let signature: OSType = 0x4E56_4243   // "NVBC"

    private let action: @MainActor () -> Void
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private(set) var registered: GlobalShortcut?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    /// Replaces the registered shortcut. Returns false when the combination is
    /// refused (another app holds it); nil clears it.
    @discardableResult
    func register(_ shortcut: GlobalShortcut?) -> Bool {
        unregister()
        guard let shortcut else { return true }
        installHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            shortcut.keyCode,
            Self.carbonModifiers(shortcut.modifiers),
            EventHotKeyID(signature: Self.signature, id: 1),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr, let ref else { return false }
        hotKeyRef = ref
        registered = shortcut
        return true
    }

    func unregister() {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        hotKeyRef = nil
        registered = nil
    }

    nonisolated static func carbonModifiers(_ modifiers: ShortcutModifiers) -> UInt32 {
        var flags = 0
        if modifiers.contains(.command) { flags |= cmdKey }
        if modifiers.contains(.option) { flags |= optionKey }
        if modifiers.contains(.control) { flags |= controlKey }
        if modifiers.contains(.shift) { flags |= shiftKey }
        return UInt32(flags)
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        // The handler outlives no one: the app keeps this object for its whole run.
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID
            )
            guard status == noErr, hotKeyID.signature == GlobalHotKey.signature else { return OSStatus(eventNotHandledErr) }
            let hotKey = Unmanaged<GlobalHotKey>.fromOpaque(context).takeUnretainedValue()
            // Carbon delivers hot keys on the main thread.
            MainActor.assumeIsolated { hotKey.action() }
            return noErr
        }, 1, &eventType, context, &handlerRef)
    }
}

/// Turns a key press in the shortcut recorder into a shortcut.
enum ShortcutRecording {
    /// nil for a bare modifier press.
    static func shortcut(from event: NSEvent) -> GlobalShortcut? {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var modifiers: ShortcutModifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        guard let key = keyLabel(for: event) else { return nil }
        return GlobalShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers, key: key)
    }

    private static let namedKeys: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    private static func keyLabel(for event: NSEvent) -> String? {
        let code = Int(event.keyCode)
        let modifierKeys = [kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option,
                            kVK_RightOption, kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function]
        guard !modifierKeys.contains(code) else { return nil }
        if let name = namedKeys[code] { return name }
        guard let characters = event.charactersIgnoringModifiers?.uppercased(), !characters.isEmpty else { return nil }
        return characters
    }
}

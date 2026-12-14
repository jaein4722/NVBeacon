import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Settings › General: records the shortcut that opens NVBeacon. Keys are read only
/// while recording, from this app's own key events.
struct GlobalShortcutRow: View {
    @Binding var shortcut: GlobalShortcut?
    @ObservedObject var store: NVBeaconStore
    let language: AppInterfaceLanguage
    @StateObject private var recorder = ShortcutRecorderModel()

    private func t(_ key: String, _ arguments: Any...) -> String {
        language.text(key, arguments: arguments)
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 8) {
                Button(recordButtonTitle) {
                    if recorder.isRecording {
                        recorder.stop(store: store)
                    } else {
                        recorder.start(store: store, onRecord: { shortcut = $0 })
                    }
                }
                .accessibilityLabel(t("Shortcut to show NVBeacon"))
                .accessibilityValue(recorder.isRecording
                    ? t("Recording")
                    : shortcut?.displayString(macOS: true) ?? t("None"))

                if shortcut != nil, !recorder.isRecording {
                    Button(t("Clear")) { shortcut = nil }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(t("Shortcut to show NVBeacon"))
                Text(caption)
                    .font(.caption)
                    .foregroundStyle(isWarning ? Color.orange : Color.secondary)
            }
        }
        .onDisappear { recorder.stop(store: store) }
    }

    private var recordButtonTitle: String {
        if recorder.isRecording { return t("Press Keys…") }
        return shortcut?.displayString(macOS: true) ?? t("Record Shortcut")
    }

    private var isWarning: Bool {
        recorder.problem != nil || (store.globalShortcutUnavailable && shortcut != nil && !recorder.isRecording)
    }

    private var caption: String {
        if let problem = recorder.problem {
            switch problem {
            case .needsCommandOrControl:
                return t("Include ⌘ or ⌃.")
            case .needsTwoModifiers:
                return t("Use at least two modifier keys, such as ⌃⌥.")
            case .windowsKeyReserved, .altGraph:
                return t("Choose another shortcut.")
            }
        }
        if recorder.isRecording {
            return t("Press Esc to cancel.")
        }
        if store.globalShortcutUnavailable, shortcut != nil {
            return t("Another app or macOS already uses this shortcut. Choose another.")
        }
        return t("Opens or closes NVBeacon from any app · Default none")
    }
}

@MainActor
private final class ShortcutRecorderModel: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var problem: GlobalShortcut.Problem?
    private var monitor: Any?

    func start(store: NVBeaconStore, onRecord: @escaping (GlobalShortcut) -> Void) {
        problem = nil
        isRecording = true
        store.isRecordingGlobalShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak store] event in
            guard let self, let store else { return event }
            if Int(event.keyCode) == kVK_Escape {
                stop(store: store)
                return nil
            }
            guard let recorded = ShortcutRecording.shortcut(from: event) else { return nil }
            if let issue = GlobalShortcut.problem(with: recorded.modifiers, windows: false) {
                problem = issue
                return nil
            }
            onRecord(recorded)
            stop(store: store)
            return nil
        }
    }

    func stop(store: NVBeaconStore) {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        isRecording = false
        if store.isRecordingGlobalShortcut { store.isRecordingGlobalShortcut = false }
    }
}

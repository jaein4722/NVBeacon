import AppKit
import Combine
import SwiftUI
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store = NVBeaconStore()
    let appUpdater = AppUpdater()
    let launchAtLoginManager = LaunchAtLoginManager()
    private let settingsOpenBridge = SettingsOpenBridge()
    private var statusItemController: StatusItemController?
    private lazy var globalHotKey = GlobalHotKey { [weak self] in
        self?.statusItemController?.toggleFromShortcut()
    }
    private var historyWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyActivationPolicy(showsDockIcon: store.settings.showsDockIcon)
        bindAppearance()
        bindActivationPolicy()
        bindSystemWakeNotifications()
        applyAppearance(for: store.settings.appearanceMode)
        configureNotificationPresentation()
        appUpdater.startIfPossible()

        let statusItemController = StatusItemController(
            store: store,
            settingsOpenBridge: settingsOpenBridge
        )
        statusItemController.showSettingsAction = { [weak self] in
            self?.showSettingsWindow()
        }
        statusItemController.showHistoryAction = { [weak self] in
            self?.showHistoryWindow()
        }
        statusItemController.checkForUpdatesAction = { [weak self] in
            NSApplication.shared.activate(ignoringOtherApps: true)
            self?.appUpdater.checkForUpdates()
        }
        statusItemController.canCheckForUpdates = { [weak self] in
            self?.appUpdater.canCheckForUpdates ?? false
        }
        self.statusItemController = statusItemController
        bindGlobalShortcut()

        if !store.settings.isConfigured {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                self?.showSettingsWindow()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await store.flushGPUHistory()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// The window and its charts are released on close, so history costs nothing
    /// while the window is not open.
    private func showHistoryWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if historyWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: GPUHistoryWindowView(store: store)))
            window.title = store.settings.resolvedLanguage.text("GPU History")
            window.setContentSize(NSSize(width: 640, height: 520))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.setFrameAutosaveName("NVBeaconGPUHistory")
            historyWindow = window
        }
        historyWindow?.makeKeyAndOrderFront(nil)
    }

    private func bindAppearance() {
        store.$settings
            .map(\.appearanceMode)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] mode in
                self?.applyAppearance(for: mode)
            }
            .store(in: &cancellables)
    }

    private func bindActivationPolicy() {
        store.$settings
            .map(\.showsDockIcon)
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] showsDockIcon in
                self?.applyActivationPolicy(showsDockIcon: showsDockIcon)
            }
            .store(in: &cancellables)
    }

    /// Registers the saved shortcut, and releases it while Settings records a new one.
    private func bindGlobalShortcut() {
        store.$settings
            .map(\.globalShortcut)
            .removeDuplicates()
            .combineLatest(store.$isRecordingGlobalShortcut.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] shortcut, isRecording in
                guard let self else { return }
                if isRecording {
                    globalHotKey.unregister()
                } else {
                    store.reportGlobalShortcutRegistration(succeeded: globalHotKey.register(shortcut))
                }
            }
            .store(in: &cancellables)
    }

    private func bindSystemWakeNotifications() {
        let notificationCenter = NSWorkspace.shared.notificationCenter

        notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.store.handleSystemWake()
            }
            .store(in: &cancellables)

        // The Mac kept running while only the display slept: recover polling, keep the timers.
        notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.store.handleDisplayWake()
            }
            .store(in: &cancellables)
    }

    private func applyAppearance(for mode: AppAppearanceMode) {
        switch mode {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    private func applyActivationPolicy(showsDockIcon: Bool) {
        let policy: NSApplication.ActivationPolicy = showsDockIcon ? .regular : .accessory
        NSApp.setActivationPolicy(policy)

        if showsDockIcon {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func configureNotificationPresentation() {
        guard Bundle.main.bundleURL.pathExtension == "app", Bundle.main.bundleIdentifier != nil else {
            return
        }

        UNUserNotificationCenter.current().delegate = self
    }

    private func showSettingsWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)

        if let openSettings = settingsOpenBridge.open {
            openSettings()
            return
        }

        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            _ = NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }
}

extension AppDelegate: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === historyWindow {
            historyWindow = nil
        }
    }
}

extension AppDelegate: UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

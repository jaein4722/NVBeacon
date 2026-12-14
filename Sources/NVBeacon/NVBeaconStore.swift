import Combine
import Foundation

struct GPUIdleWatchTrackingState: Equatable, Sendable {
    var idleSince: Date?
    var hasHandledCurrentIdleStretch = false
    /// A notification for this stretch failed and the user was told once; it is retried each poll.
    var hasReportedFailedAlert = false
    var lastSampleAt: Date?

    /// A gap this long between samples (sleep, a stalled server) means the GPU was
    /// not observed, so its idle stretch starts again at the next sample.
    static func maximumSampleGap(pollIntervalSeconds: Int) -> TimeInterval {
        max(120, TimeInterval(pollIntervalSeconds) * 3)
    }

    /// Records one sample and returns how long the GPU has been idle, or nil when busy.
    /// An alert already sent for this stretch is not repeated after a gap.
    mutating func record(isIdle: Bool, at date: Date, maximumGap: TimeInterval) -> TimeInterval? {
        defer { lastSampleAt = date }
        guard isIdle else {
            idleSince = nil
            hasHandledCurrentIdleStretch = false
            hasReportedFailedAlert = false
            return nil
        }
        if let lastSampleAt, date.timeIntervalSince(lastSampleAt) > maximumGap {
            idleSince = nil
        }
        let start = idleSince ?? date
        idleSince = start
        return date.timeIntervalSince(start)
    }
}

private struct ServerRefreshContext: Sendable {
    let serverID: String
    let server: ServerConfig
    let connectionSettings: AppSettings
    let password: String?
    let detectedSSHUsername: String?
    let detectedSSHUserID: Int?
    let samplesUserUtilization: Bool
}

private enum ServerRefreshResult: Sendable {
    case success(serverID: String, reading: ServerReading, detectedSSHUserID: Int?, userUtilization: [Int: [String: Double]]?)
    case failure(serverID: String, message: String, outcome: PollOutcome)
    case cancelled(serverID: String)
}

@MainActor
final class NVBeaconStore: ObservableObject {
    @Published private(set) var settings: AppSettings
    @Published private(set) var serverStates: [ServerRuntimeState]
    @Published private(set) var snapshot: GPUSnapshot?
    @Published private(set) var isRefreshing = false
    @Published private(set) var lastErrorMessage: String?
    @Published private(set) var noticeMessage: String?
    @Published private(set) var notificationPermissionState: NotificationPermissionState = .unsupported
    @Published private(set) var passwordSessionState: SSHPasswordSessionState
    @Published private(set) var loadingProcessDetailGPUIds = Set<String>()
    @Published private(set) var watchedProcesses = [ProcessExitWatch]()
    @Published private(set) var watchedIdleGPUs = [GPUIdleWatch]()
    @Published private(set) var notificationHistory = [NotificationHistoryEntry]()
    @Published private(set) var detectedSSHUsername: String?
    @Published private(set) var collapsedHostServerIDs = Set<String>()
    @Published private(set) var collapsedServerIDs = Set<String>()
    /// Completed minutes only, so observers update at most once a minute per server.
    @Published private(set) var gpuHistory = [String: [GPUHistorySample]]()
    @Published private(set) var gpuHistoryErrors = [String: String]()
    /// The saved global shortcut could not be registered (another app holds it).
    @Published private(set) var globalShortcutUnavailable = false
    /// Settings is recording a new shortcut: the current one is released meanwhile,
    /// so pressing it again reaches the recorder.
    @Published var isRecordingGlobalShortcut = false
    private let historyArchive = GPUHistoryArchive()
    private var lastUserUtilizationSampleAt = [String: Date]()

    private let fetcher: SSHMetricsFetcher
    private let notificationManager: ProcessExitNotificationManager
    private let userDefaults: UserDefaults
    private let passwordStore: SSHPasswordStore
    private let settingsKey = "nvbeacon.settings"
    private let watchedProcessesKey = "nvbeacon.process_exit_watches"
    private let watchedIdleGPUsKey = "nvbeacon.gpu_idle_watches"
    private let notificationHistoryKey = "nvbeacon.notification_history"
    private let collapsedHostSectionsKey = "nvbeacon.collapsed_host_sections"
    private let collapsedServersKey = "nvbeacon.collapsed_servers"
    private let passwordStoredHintKey = "nvbeacon.password_saved_hint"
    private let passwordStoredHintPrefix = "nvbeacon.password_saved_hint."
    private let passwordAuthWarningAcknowledgedKey = "nvbeacon.password_auth_warning_acknowledged"
    private var pollingTask: Task<Void, Never>?
    private(set) var pollingGeneration = 0
    private var idleWatchTrackingStates = [String: GPUIdleWatchTrackingState]()
    private var unlockedSSHPasswords = [String: String]()
    private var networkSamples = [String: NetworkSample]()
    private var cpuSamples = [String: HostCPUSample]()
    private var passwordAuthWarningAcknowledgedThisSession = false
    /// Server connection alerts, fed by every refresh result.
    private var connectionAlerts = ConnectionAlertTracker()

    private var language: AppInterfaceLanguage {
        settings.resolvedLanguage
    }

    private func t(_ key: String, _ arguments: Any...) -> String {
        language.text(key, arguments: arguments)
    }

    init(
        fetcher: SSHMetricsFetcher = SSHMetricsFetcher(),
        notificationManager: ProcessExitNotificationManager = ProcessExitNotificationManager(),
        userDefaults: UserDefaults = .standard
    ) {
        let passwordStore = SSHPasswordStore()
        let settings = Self.loadSettings(from: userDefaults)
        let initialServerStates = Self.initialServerStates(
            for: settings,
            passwordStore: passwordStore,
            userDefaults: userDefaults
        )

        self.fetcher = fetcher
        self.notificationManager = notificationManager
        self.userDefaults = userDefaults
        self.passwordStore = passwordStore
        self.settings = settings
        self.connectionAlerts = ConnectionAlertTracker(alertDelay: TimeInterval(settings.connectionAlertDelayMinutes * 60))
        self.serverStates = initialServerStates
        self.detectedSSHUsername = initialServerStates.first?.detectedSSHUsername
        self.passwordSessionState = initialServerStates.first?.passwordSessionState ?? .notRequired
        self.watchedProcesses = Self.loadWatchedProcesses(from: userDefaults)
        self.watchedIdleGPUs = Self.loadWatchedIdleGPUs(from: userDefaults)
        self.notificationHistory = Self.loadNotificationHistory(from: userDefaults)
        self.collapsedHostServerIDs = Set(userDefaults.stringArray(forKey: collapsedHostSectionsKey) ?? [])
            .intersection(Set(initialServerStates.map(\.id)))
        self.collapsedServerIDs = Set(userDefaults.stringArray(forKey: collapsedServersKey) ?? [])
            .intersection(Set(initialServerStates.map(\.id)))
        self.lastErrorMessage = settings.isConfigured
            ? Self.initialStatusMessage(for: initialServerStates, language: settings.resolvedLanguage)
            : settings.resolvedLanguage.text("Enter an SSH target to start polling.")

        syncAggregateRuntimeState()
        configurePolling(resetState: false)
        Task { [weak self] in
            await self?.refreshNotificationPermissionState()
        }
        Task { [weak self] in
            await self?.loadGPUHistory()
        }
    }

    deinit {
        pollingTask?.cancel()
    }

    var menuBarTitle: String {
        if settings.menuBarDisplayMode == .iconOnly {
            return ""
        }

        guard settings.isConfigured else { return "GPU --" }

        if totalGPUCount > 0 {
            return menuBarTitleText()
        }

        if isRefreshing {
            return "GPU ..."
        }

        if hasServerError {
            return "GPU !"
        }

        return settings.pollableServers.isEmpty ? t("GPU off") : "GPU --"
    }

    var menuBarSymbolName: String {
        if hasServerError && settings.isConfigured {
            return "exclamationmark.triangle.fill"
        }

        return "memorychip.fill"
    }

    var menuBarToolTip: String {
        guard settings.isConfigured else {
            return t("NVBeacon: configure a server to start polling.")
        }

        if totalGPUCount > 0 {
            var lines = [
                t("Average %@%% · Busy %@/%@ · Processes %@", fleetAverageUtilization, fleetBusyCount, totalGPUCount, totalProcessCount)
            ]

            let serverLines = serverStates.map { state -> String in
                let baseLine: String
                if let snapshot = state.snapshot {
                    let busyCount = snapshot.busyCount(using: settings)
                    baseLine = "\(state.server.displayName): \(snapshot.averageUtilization)% · \(busyCount)/\(snapshot.gpus.count)"
                } else if let error = state.lastErrorMessage {
                    baseLine = "\(state.server.displayName): \(error)"
                } else {
                    baseLine = "\(state.server.displayName): --"
                }

                guard let networkUsage = state.networkUsage else {
                    return baseLine
                }

                return "\(baseLine) · \(networkUsage.rateSummary)"
            }
            lines.append(contentsOf: serverLines)
            return lines.joined(separator: "\n")
        }

        if isRefreshing {
            return t("NVBeacon: refreshing server status.")
        }

        if let lastErrorMessage {
            return lastErrorMessage
        }

        if settings.pollableServers.isEmpty {
            return t("NVBeacon: no enabled server is ready for polling.")
        }

        return "NVBeacon"
    }

    var shouldHighlightMyProcesses: Bool {
        settings.highlightsMyProcesses
    }

    var watchedProcessCount: Int {
        watchedProcesses.count
    }

    var watchedIdleGPUCount: Int {
        watchedIdleGPUs.count
    }

    var watchedNotificationCount: Int {
        watchedProcessCount + watchedIdleGPUCount
    }

    var recentNotificationHistory: [NotificationHistoryEntry] {
        NotificationHistoryEntry.recentEntries(from: notificationHistory)
    }

    var shouldWarnBeforeEnablingPasswordAuth: Bool {
        !passwordAuthWarningAcknowledgedThisSession && !userDefaults.bool(forKey: passwordAuthWarningAcknowledgedKey)
    }

    var configuredServerCount: Int {
        serverStates.count
    }

    var pollableServerCount: Int {
        serverStates.filter { $0.server.isPollable }.count
    }

    var failedServerCount: Int {
        serverStates.filter { $0.lastErrorMessage != nil }.count
    }

    var totalGPUCount: Int {
        serverStates.reduce(0) { $0 + ($1.snapshot?.gpus.count ?? 0) }
    }

    var totalProcessCount: Int {
        serverStates.reduce(0) { $0 + ($1.snapshot?.totalProcessCount ?? 0) }
    }

    var fleetAverageUtilization: Int {
        let allGPUs = serverStates.compactMap(\.snapshot).flatMap(\.gpus).filter(\.isUtilizationKnown)
        guard !allGPUs.isEmpty else { return 0 }
        return allGPUs.map(\.utilization).reduce(0, +) / allGPUs.count
    }

    var fleetBusyCount: Int {
        serverStates.reduce(0) { total, state in
            total + (state.snapshot?.busyCount(using: settings) ?? 0)
        }
    }

    /// The oldest data that feeds the totals. Servers refresh independently, so the
    /// newest time would always look fresh and hide a server that stopped answering.
    var oldestSnapshotDate: Date? {
        serverStates.compactMap { $0.snapshot?.takenAt }.min()
    }

    /// Data older than two refresh intervals plus the SSH timeout has missed refreshes.
    nonisolated static func isSnapshotStale(takenAt: Date, now: Date = Date(), pollIntervalSeconds: Int) -> Bool {
        now.timeIntervalSince(takenAt) > GPUSnapshot.staleAge(refreshIntervalSeconds: pollIntervalSeconds)
    }

    private var hasServerError: Bool {
        serverStates.contains { $0.lastErrorMessage != nil }
    }

    private func menuBarTitleText() -> String {
        switch settings.menuBarDisplayMode {
        case .averageAndBusy:
            return "GPU \(fleetAverageUtilization)% · \(fleetBusyCount)/\(totalGPUCount)"
        case .averageOnly:
            return "GPU \(fleetAverageUtilization)%"
        case .busyOnly:
            return "GPU \(fleetBusyCount)/\(totalGPUCount)"
        case .iconOnly:
            return ""
        }
    }

    func applySettings(_ newSettings: AppSettings) {
        let normalized = newSettings.normalized()
        guard normalized != settings else { return }
        let needsPollingRestart = PollingConfiguration(normalized) != PollingConfiguration(settings)
        let serversChanged = normalized.configuredServers != settings.configuredServers
        let hostCollectionChanged = normalized.hostMetricsOptions != settings.hostMetricsOptions

        let previousServerStates = Dictionary(uniqueKeysWithValues: serverStates.map { ($0.id, $0) })
        let previousServerIDs = Set(serverStates.map(\.id))
        let previousSettings = settings

        settings = normalized
        noticeMessage = nil
        updateConnectionAlerts(from: previousSettings)
        if serversChanged {
            reconcileServerStates(previousServerStates: previousServerStates, resetsRefreshState: needsPollingRestart)
        }

        let currentServerIDs = Set(serverStates.map(\.id))
        for removedServerID in previousServerIDs.subtracting(currentServerIDs) {
            unlockedSSHPasswords.removeValue(forKey: removedServerID)
            networkSamples.removeValue(forKey: removedServerID)
            cpuSamples.removeValue(forKey: removedServerID)
        }

        if hostCollectionChanged {
            cpuSamples.removeAll()
            networkSamples.removeAll()
            for index in serverStates.indices {
                serverStates[index].networkUsage = nil
                serverStates[index].snapshot?.hostCPU = nil
                serverStates[index].snapshot?.hostCPUSample = nil
                serverStates[index].snapshot?.networkSample = nil
                if !normalized.hostMetricsOptions.memory {
                    serverStates[index].snapshot?.hostMemory = nil
                }
            }
        }

        if serversChanged {
            collapsedHostServerIDs.formIntersection(currentServerIDs)
            collapsedServerIDs.formIntersection(currentServerIDs)
            userDefaults.set(collapsedHostServerIDs.sorted(), forKey: collapsedHostSectionsKey)
            userDefaults.set(collapsedServerIDs.sorted(), forKey: collapsedServersKey)
            reconcileWatchesWithCurrentServers()
        }
        persistSettings()
        syncAggregateRuntimeState()
        if needsPollingRestart {
            configurePolling(resetState: true)
        }
    }

    func isHostInfoExpanded(for serverID: String) -> Bool {
        !collapsedHostServerIDs.contains(serverID)
    }

    func setHostInfoExpanded(_ isExpanded: Bool, for serverID: String) {
        guard serverStates.contains(where: { $0.id == serverID }) else { return }
        if isExpanded {
            collapsedHostServerIDs.remove(serverID)
        } else {
            collapsedHostServerIDs.insert(serverID)
        }
        userDefaults.set(collapsedHostServerIDs.sorted(), forKey: collapsedHostSectionsKey)
    }

    func isServerExpanded(for serverID: String) -> Bool {
        !collapsedServerIDs.contains(serverID)
    }

    func setServerExpanded(_ isExpanded: Bool, for serverID: String) {
        guard serverStates.contains(where: { $0.id == serverID }) else { return }
        if isExpanded {
            collapsedServerIDs.remove(serverID)
        } else {
            collapsedServerIDs.insert(serverID)
        }
        userDefaults.set(collapsedServerIDs.sorted(), forKey: collapsedServersKey)
    }

    func savePasswordForCurrentSession(_ password: String) {
        guard let serverID = serverStates.first?.id else { return }
        savePassword(password, for: serverID)
    }

    func savePassword(_ password: String, for serverID: String) {
        let trimmedPassword = password.trimmingCharacters(in: .newlines)
        guard let server = server(for: serverID) else { return }
        guard server.sshAuthenticationMode == .passwordBased else { return }
        guard !trimmedPassword.isEmpty else {
            lastErrorMessage = t("Enter an SSH password before saving it.")
            return
        }

        do {
            try passwordStore.savePassword(trimmedPassword, account: server.keychainAccount)
            userDefaults.set(true, forKey: passwordStoredHintKey(for: serverID))
            if serverStates.count == 1 {
                userDefaults.set(true, forKey: passwordStoredHintKey)
            }
            unlockedSSHPasswords[serverID] = trimmedPassword
            updateServerState(serverID) { state in
                state.passwordSessionState = .unlocked
                state.lastErrorMessage = nil
            }
            lastErrorMessage = nil
            noticeMessage = t("SSH password saved and unlocked for this app session.")
            syncAggregateRuntimeState()
            refreshNow()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func unlockSavedPasswordForCurrentSession() {
        guard let serverID = serverStates.first?.id else { return }
        unlockSavedPassword(for: serverID)
    }

    func unlockSavedPassword(for serverID: String) {
        guard let server = server(for: serverID) else { return }
        guard server.sshAuthenticationMode == .passwordBased else { return }

        do {
            let password = try loadPassword(for: server)
            guard !password.isEmpty else {
                userDefaults.set(false, forKey: passwordStoredHintKey(for: serverID))
                unlockedSSHPasswords.removeValue(forKey: serverID)
                updateServerState(serverID) { state in
                    state.passwordSessionState = .missing
                    state.lastErrorMessage = missingPasswordSessionMessage()
                }
                lastErrorMessage = missingPasswordSessionMessage()
                noticeMessage = t("There is no saved SSH password in Keychain.")
                syncAggregateRuntimeState()
                return
            }

            userDefaults.set(true, forKey: passwordStoredHintKey(for: serverID))
            unlockedSSHPasswords[serverID] = password
            updateServerState(serverID) { state in
                state.passwordSessionState = .unlocked
                state.lastErrorMessage = nil
            }
            lastErrorMessage = nil
            noticeMessage = t("SSH password unlocked for this app session.")
            syncAggregateRuntimeState()
            refreshNow()
        } catch {
            updateServerState(serverID) { state in
                state.passwordSessionState = hasSavedPasswordHint(for: server) ? .locked : .missing
                state.lastErrorMessage = error.localizedDescription
            }
            lastErrorMessage = error.localizedDescription
            syncAggregateRuntimeState()
        }
    }

    func forgetSavedPassword() {
        guard let serverID = serverStates.first?.id else { return }
        forgetSavedPassword(for: serverID)
    }

    func forgetSavedPassword(for serverID: String) {
        guard let server = server(for: serverID) else { return }

        do {
            try passwordStore.deletePassword(account: server.keychainAccount)
            userDefaults.set(false, forKey: passwordStoredHintKey(for: serverID))
            if serverStates.count == 1 {
                userDefaults.set(false, forKey: passwordStoredHintKey)
            }
            unlockedSSHPasswords.removeValue(forKey: serverID)
            updateServerState(serverID) { state in
                state.passwordSessionState = server.sshAuthenticationMode == .passwordBased ? .missing : .notRequired
                state.lastErrorMessage = server.sshAuthenticationMode == .passwordBased ? missingPasswordSessionMessage() : nil
            }
            lastErrorMessage = server.sshAuthenticationMode == .passwordBased ? missingPasswordSessionMessage() : nil
            noticeMessage = t("Removed the saved SSH password from Keychain.")
            syncAggregateRuntimeState()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    func acknowledgePasswordAuthWarning(skipFutureWarnings: Bool) {
        passwordAuthWarningAcknowledgedThisSession = true
        if skipFutureWarnings {
            userDefaults.set(true, forKey: passwordAuthWarningAcknowledgedKey)
        }
    }

    func resetConfiguration() {
        pollingTask?.cancel()

        for server in settings.configuredServers {
            try? passwordStore.deletePassword(account: server.keychainAccount)
            userDefaults.removeObject(forKey: passwordStoredHintKey(for: server.id))
        }

        do {
            try passwordStore.deletePassword()
        } catch {
            lastErrorMessage = error.localizedDescription
        }

        settings = AppSettings()
        serverStates = []
        detectedSSHUsername = nil
        unlockedSSHPasswords = [:]
        networkSamples = [:]
        cpuSamples = [:]
        collapsedHostServerIDs = []
        collapsedServerIDs = []
        passwordSessionState = .notRequired
        snapshot = nil
        watchedProcesses = []
        watchedIdleGPUs = []
        idleWatchTrackingStates = [:]
        notificationHistory = []
        userDefaults.removeObject(forKey: settingsKey)
        userDefaults.removeObject(forKey: watchedProcessesKey)
        userDefaults.removeObject(forKey: watchedIdleGPUsKey)
        userDefaults.removeObject(forKey: notificationHistoryKey)
        userDefaults.removeObject(forKey: collapsedHostSectionsKey)
        userDefaults.removeObject(forKey: collapsedServersKey)
        userDefaults.removeObject(forKey: passwordStoredHintKey)
        lastErrorMessage = t("Enter an SSH target to start polling.")
        noticeMessage = nil
        configurePolling(resetState: false)
    }

    func refreshNow() {
        restartPollingAndRefresh(resetErrorState: false)
    }

    /// Runs one collection for `server` as configured right now, without touching
    /// the monitored state. `password` is a password typed but not yet saved.
    func testConnection(_ server: ServerConfig, password: String? = nil) async -> ConnectionTestOutcome {
        let typedPassword = password?.trimmingCharacters(in: .newlines) ?? ""
        let sessionPassword = currentSessionPassword(for: server.id)
        let effectivePassword = typedPassword.isEmpty ? sessionPassword : typedPassword
        if server.sshAuthenticationMode == .passwordBased && effectivePassword.isEmpty {
            return .failure(message: missingPasswordSessionMessage())
        }
        do {
            let reading = try await fetcher.fetchSummary(
                settings: Self.connectionTestSettings(for: server, from: settings),
                password: effectivePassword.isEmpty ? nil : effectivePassword
            )
            return .success(gpuCount: reading.snapshot.gpus.count)
        } catch is CancellationError {
            return .failure(message: t("The test was cancelled."))
        } catch {
            return .failure(message: error.localizedDescription)
        }
    }

    /// A test always logs in again: a connection kept open for polling is shared by
    /// every server with the same host, port and user, so it would pass a changed key or password.
    nonisolated static func connectionTestSettings(for server: ServerConfig, from settings: AppSettings) -> AppSettings {
        var testSettings = server.normalized().connectionSettings(from: settings)
        testSettings.sshConnectionReuseMode = .newConnectionEachRefresh
        return testSettings
    }

    /// Display preferences changed from the popover, the window or the menu.
    /// They are not part of `PollingConfiguration`, so collection keeps running.
    func setDisplayMode(_ mode: MonitorDisplayMode) {
        guard settings.displayMode != mode else { return }
        var updated = settings
        updated.displayMode = mode
        applySettings(updated)
    }

    func setKeepsWindowOnTop(_ keepsOnTop: Bool) {
        guard settings.keepsWindowOnTop != keepsOnTop else { return }
        var updated = settings
        updated.keepsWindowOnTop = keepsOnTop
        applySettings(updated)
    }

    func refreshNow(serverID: String) {
        Task {
            await refresh(serverIDs: [serverID])
        }
    }

    func handleSystemWake() {
        // Time asleep was not observed: idle stretches start again after waking.
        for id in idleWatchTrackingStates.keys {
            idleWatchTrackingStates[id]?.idleSince = nil
        }
        connectionAlerts.systemWoke()
        restartPollingAndRefresh(resetErrorState: false)
    }

    func handleDisplayWake() {
        restartPollingAndRefresh(resetErrorState: false)
    }

    func reportGlobalShortcutRegistration(succeeded: Bool) {
        if globalShortcutUnavailable == succeeded { globalShortcutUnavailable = !succeeded }
    }

    // MARK: Server connection alerts

    /// Whether a failed refresh means the server could not be reached.
    nonisolated static func pollOutcome(for error: any Error) -> PollOutcome {
        switch error as? SSHMetricsFetcher.FetchError {
        case .commandTimedOut?:
            return .unreachable
        case .commandFailed(let status, let message)?:
            return PollOutcome.failure(exitStatus: status, message: message)
        default:
            if let error = error as? ProcessCommandRunner.RunError, error == .timedOut { return .unreachable }
            return .failedOtherwise
        }
    }

    private func recordConnection(_ outcome: PollOutcome, serverID: String) {
        guard settings.alertsServerConnection,
              connectionAlerts.record(outcome, serverID: serverID) else { return }
        // Changes that follow within the window go out in the same notification.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(ConnectionAlertTracker.batchWindow))
            await self?.deliverConnectionAlerts()
        }
    }

    private func updateConnectionAlerts(from previous: AppSettings) {
        let delay = TimeInterval(settings.connectionAlertDelayMinutes * 60)
        guard settings.alertsServerConnection else {
            connectionAlerts = ConnectionAlertTracker(alertDelay: delay)
            return
        }
        connectionAlerts.alertDelay = delay
        if !previous.alertsServerConnection {
            Task { await requestNotificationPermissionForConnectionAlerts() }
        }
        // Removed, disabled or reconnected-elsewhere servers start over.
        let unchanged = settings.pollableServers.filter { server in
            previous.pollableServers.contains { $0.id == server.id && $0.connectionFingerprint == server.connectionFingerprint }
        }
        connectionAlerts.keepOnly(serverIDs: Set(unchanged.map(\.id)))
    }

    private func requestNotificationPermissionForConnectionAlerts() async {
        guard await notificationManager.requestAuthorizationIfNeeded() else { return }
        notificationPermissionState = await notificationManager.authorizationStatus()
    }

    private func deliverConnectionAlerts() async {
        // Servers that are actually being tried: not waiting for a password.
        let monitored = Set(serverStates.filter { state in
            state.server.isPollable
                && !(state.server.sshAuthenticationMode == .passwordBased && currentSessionPassword(for: state.id).isEmpty)
        }.map(\.id))
        guard settings.alertsServerConnection,
              let batch = connectionAlerts.takeBatch(monitoredServerIDs: monitored) else { return }
        let names = Dictionary(serverStates.map { ($0.id, $0.server.displayName) }, uniquingKeysWith: { first, _ in first })
        func name(_ id: String) -> String { names[id] ?? id }
        let errors = Dictionary(serverStates.compactMap { state in state.lastErrorMessage.map { (state.id, $0) } },
                                uniquingKeysWith: { first, _ in first })

        let translations = AppInterfaceLanguage.translations
        var sent = 0
        for message in ConnectionAlertText.messages(for: batch, names: names, errors: errors,
                                                    translations: translations, language: language.code) {
            if await notificationManager.sendConnectionNotification(title: message.title, body: message.body) { sent += 1 }
        }

        for id in batch.disconnected {
            appendNotificationHistory(NotificationHistoryEntry(kind: .serverDisconnected, connectionLabel: name(id), detail: errors[id]))
        }
        for back in batch.reconnected {
            appendNotificationHistory(NotificationHistoryEntry(
                kind: .serverReconnected, connectionLabel: name(back.serverID),
                detail: ConnectionAlertText.reconnectDetail(downtime: back.downtime, translations: translations, language: language.code)))
        }
        if sent == 0 {
            noticeMessage = t("A server connection changed, but sending the macOS notification failed.")
        }
    }

    func loadProcessDetails(for gpuID: Int) {
        guard let serverID = serverStates.first?.id else { return }
        loadProcessDetails(for: gpuID, on: serverID)
    }

    func loadProcessDetails(for gpuID: Int, on serverID: String) {
        Task {
            await refreshProcessDetails(for: gpuID, on: serverID)
        }
    }

    func isLoadingProcessDetails(for gpuID: Int) -> Bool {
        guard let serverID = serverStates.first?.id else { return false }
        return isLoadingProcessDetails(for: gpuID, on: serverID)
    }

    func isLoadingProcessDetails(for gpuID: Int, on serverID: String) -> Bool {
        loadingProcessDetailGPUIds.contains(scopedGPUKey(serverID: serverID, gpuID: gpuID))
    }

    func passwordSessionState(for serverID: String) -> SSHPasswordSessionState {
        serverState(for: serverID)?.passwordSessionState ?? .notRequired
    }

    func isWatchingExit(for process: GPUProcessReading) -> Bool {
        guard let serverID = serverStates.first?.id else { return false }
        return isWatchingExit(for: process, on: serverID)
    }

    func isWatchingExit(for process: GPUProcessReading, on serverID: String) -> Bool {
        guard let server = server(for: serverID) else { return false }
        return watchedProcesses.contains { $0.matches(process) && $0.connectionFingerprint == server.connectionFingerprint }
    }

    func isCurrentUserProcess(_ process: GPUProcessReading) -> Bool {
        guard let serverID = serverStates.first?.id else { return false }
        return isCurrentUserProcess(process, on: serverID)
    }

    func isCurrentUserProcess(_ process: GPUProcessReading, on serverID: String) -> Bool {
        guard settings.highlightsMyProcesses else { return false }
        guard let state = serverState(for: serverID) else { return false }

        if let detectedSSHUserID = state.detectedSSHUserID, let processUserID = process.userID {
            return processUserID == detectedSSHUserID
        }

        guard let detectedSSHUsername = state.detectedSSHUsername else { return false }
        return process.user?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == detectedSSHUsername
    }

    func hasCurrentUserProcess(on gpu: GPUReading) -> Bool {
        guard let serverID = serverStates.first?.id else { return false }
        return hasCurrentUserProcess(on: gpu, on: serverID)
    }

    func hasCurrentUserProcess(on gpu: GPUReading, on serverID: String) -> Bool {
        gpu.processes.contains { isCurrentUserProcess($0, on: serverID) }
    }

    func isWatchingIdle(for gpu: GPUReading) -> Bool {
        guard let serverID = serverStates.first?.id else { return false }
        return isWatchingIdle(for: gpu, on: serverID)
    }

    func isWatchingIdle(for gpu: GPUReading, on serverID: String) -> Bool {
        guard let server = server(for: serverID) else { return false }
        return watchedIdleGPUs.contains { $0.connectionFingerprint == server.connectionFingerprint && $0.matches(gpu) }
    }

    func toggleExitWatch(for process: GPUProcessReading, on gpu: GPUReading) {
        guard let serverID = serverStates.first?.id else { return }
        toggleExitWatch(for: process, on: gpu, serverID: serverID)
    }

    func toggleExitWatch(for process: GPUProcessReading, on gpu: GPUReading, serverID: String) {
        Task {
            await toggleExitWatchTask(for: process, on: gpu, serverID: serverID)
        }
    }

    func toggleIdleWatch(for gpu: GPUReading) {
        guard let serverID = serverStates.first?.id else { return }
        toggleIdleWatch(for: gpu, serverID: serverID)
    }

    func toggleIdleWatch(for gpu: GPUReading, serverID: String) {
        Task {
            await toggleIdleWatchTask(for: gpu, serverID: serverID)
        }
    }

    func removeProcessWatch(_ watch: ProcessExitWatch) {
        guard let existingIndex = watchedProcesses.firstIndex(where: { $0.id == watch.id }) else { return }

        let removedWatch = watchedProcesses.remove(at: existingIndex)
        persistWatchedProcesses()
        noticeMessage = t("Process exit alert disabled.")
        appendNotificationHistory(NotificationHistoryEntry(kind: .watchRemoved, watch: removedWatch))
    }

    func removeIdleWatch(_ watch: GPUIdleWatch) {
        guard let existingIndex = watchedIdleGPUs.firstIndex(where: { $0.id == watch.id }) else { return }

        let removedWatch = watchedIdleGPUs.remove(at: existingIndex)
        idleWatchTrackingStates.removeValue(forKey: removedWatch.id)
        persistWatchedIdleGPUs()
        noticeMessage = t("GPU idle alert disabled.")
        appendNotificationHistory(NotificationHistoryEntry(kind: .idleWatchRemoved, idleWatch: removedWatch))
    }

    func refreshNotificationPermissionState() async {
        notificationPermissionState = await notificationManager.authorizationStatus()
    }

    func requestNotificationPermission() {
        Task {
            let state = await notificationManager.requestAuthorization()
            notificationPermissionState = state

            let connectionLabel = serverStates.first?.server.displayName
            switch state {
            case .authorized:
                noticeMessage = t("macOS notification permission enabled.")
                appendNotificationHistory(NotificationHistoryEntry(kind: .permissionEnabled, connectionLabel: connectionLabel))
            case .denied:
                noticeMessage = t("Notification permission was denied. Enable NVBeacon notifications in System Settings.")
                appendNotificationHistory(NotificationHistoryEntry(kind: .permissionDenied, connectionLabel: connectionLabel))
            case .notDetermined:
                noticeMessage = t("Could not determine the notification permission state.")
            case .unsupported:
                noticeMessage = t("macOS notifications are available only when running the bundled app (.app).")
            }
        }
    }

    func sendTestNotification() {
        Task {
            let state = await notificationManager.authorizationStatus()
            notificationPermissionState = state

            guard state == .authorized else {
                noticeMessage = t("Allow macOS notification permission first.")
                return
            }

            let didSchedule = await notificationManager.sendTestNotification()
            noticeMessage = didSchedule
                ? t("A test notification will be sent in 1 second.")
                : t("Failed to schedule the test notification.")

            if didSchedule {
                appendNotificationHistory(NotificationHistoryEntry(kind: .testNotificationScheduled, connectionLabel: serverStates.first?.server.displayName))
            }
        }
    }

    private func configurePolling(resetState: Bool) {
        pollingTask?.cancel()
        pollingGeneration &+= 1
        for index in serverStates.indices {
            serverStates[index].isRefreshing = false
        }
        isRefreshing = false

        if resetState {
            for index in serverStates.indices {
                serverStates[index].lastErrorMessage = nil
            }
            lastErrorMessage = nil
        }

        guard settings.isConfigured else {
            snapshot = nil
            lastErrorMessage = t("Enter an SSH target to start polling.")
            return
        }

        guard !settings.pollableServers.isEmpty else {
            snapshot = nil
            lastErrorMessage = t("Enable at least one configured server to start polling.")
            return
        }

        pollingTask = Task { [weak self] in
            await self?.pollLoop()
        }
    }

    private func restartPollingAndRefresh(resetErrorState: Bool) {
        isRefreshing = false
        for index in serverStates.indices {
            serverStates[index].isRefreshing = false
        }
        configurePolling(resetState: resetErrorState)
    }

    private func pollLoop() async {
        await PerServerPolling.run(
            serverIDs: settings.pollableServers.map(\.id),
            interval: { [weak self] in await self?.pollInterval ?? .seconds(10) },
            refresh: { [weak self] serverID in await self?.refresh(serverIDs: [serverID]) }
        )
    }

    private var pollInterval: Duration {
        .seconds(settings.pollIntervalSeconds)
    }

    private func refresh(serverIDs: Set<String>? = nil) async {
        let generation = pollingGeneration
        // Servers refresh independently; skip only the ones already in flight.
        let targetStates = serverStates.filter { state in
            state.server.isPollable && !state.isRefreshing && (serverIDs?.contains(state.id) ?? true)
        }
        guard !targetStates.isEmpty else {
            syncAggregateRuntimeState()
            return
        }

        var contexts = [ServerRefreshContext]()

        for state in targetStates {
            let server = state.server
            let password = currentSessionPassword(for: server.id)

            if server.sshAuthenticationMode == .passwordBased && password.isEmpty {
                updateServerState(server.id) { state in
                    state.lastErrorMessage = missingPasswordSessionMessage()
                    state.passwordSessionState = synchronizedPasswordSessionState(for: server)
                }
                continue
            }

            updateServerState(server.id) { state in
                state.isRefreshing = true
            }

            contexts.append(
                ServerRefreshContext(
                    serverID: server.id,
                    server: server,
                    connectionSettings: server.connectionSettings(from: settings),
                    password: password.isEmpty ? nil : password,
                    detectedSSHUsername: state.detectedSSHUsername,
                    detectedSSHUserID: state.detectedSSHUserID,
                    samplesUserUtilization: claimUserUtilizationSample(for: server.id)
                )
            )
        }

        syncAggregateRuntimeState()
        guard !contexts.isEmpty else { return }

        await withTaskGroup(of: ServerRefreshResult.self) { group in
            for context in contexts {
                group.addTask { [fetcher] in
                    do {
                        // Concurrent with the summary, so pmon's one-second sample adds no latency.
                        async let userUtilization: [Int: [String: Double]]? = context.samplesUserUtilization
                            ? (try? await fetcher.fetchUserUtilization(settings: context.connectionSettings, password: context.password))
                            : nil
                        let fetchedReading = try await fetcher.fetchSummary(
                            settings: context.connectionSettings,
                            password: context.password
                        )

                        var detectedUserID = context.detectedSSHUserID
                        if context.connectionSettings.highlightsMyProcesses,
                           detectedUserID == nil,
                           let username = context.detectedSSHUsername {
                            detectedUserID = try? await fetcher.fetchRemoteUserID(
                                settings: context.connectionSettings,
                                username: username,
                                password: context.password
                            )
                        } else if !context.connectionSettings.highlightsMyProcesses {
                            detectedUserID = nil
                        }

                        return .success(
                            serverID: context.serverID,
                            reading: fetchedReading,
                            detectedSSHUserID: detectedUserID,
                            userUtilization: await userUtilization
                        )
                    } catch is CancellationError {
                        return .cancelled(serverID: context.serverID)
                    } catch {
                        return .failure(serverID: context.serverID, message: error.localizedDescription,
                                        outcome: NVBeaconStore.pollOutcome(for: error))
                    }
                }
            }

            for await result in group {
                // A command already running during a connection/settings change
                // must not replace the new connection's state when it finishes.
                guard generation == pollingGeneration else { continue }
                switch result {
                case .success(let serverID, let reading, let detectedSSHUserID, let userUtilization):
                    guard let state = serverState(for: serverID) else { continue }
                    var mergedSnapshot = reading.snapshot.mergingResolvedProcessMetadata(from: state.snapshot)
                    mergedSnapshot.hostCPU = updateCPUUsage(for: serverID, sample: mergedSnapshot.hostCPUSample)
                    let networkUsage = updateNetworkUsage(for: serverID, sample: reading.networkSample)
                    // The server stays marked as refreshing until the work below is done, so a
                    // manual refresh in the meantime cannot check the same exited process twice.
                    updateServerState(serverID) { state in
                        state.snapshot = mergedSnapshot
                        state.networkUsage = networkUsage
                        state.detectedSSHUserID = settings.highlightsMyProcesses ? detectedSSHUserID : nil
                        state.lastErrorMessage = nil
                    }
                    recordConnection(.reachable, serverID: serverID)

                    if let server = server(for: serverID) {
                        if settings.recordsGPUHistory {
                            await recordGPUHistory(reading.snapshot, userUtilization: userUtilization, server: server)
                        }
                        let password = currentSessionPassword(for: serverID)
                        await evaluateWatchedProcesses(
                            using: mergedSnapshot,
                            server: server,
                            password: password.isEmpty ? nil : password
                        )
                        await evaluateWatchedIdleGPUs(using: mergedSnapshot, server: server)
                    }
                    if generation == pollingGeneration {
                        updateServerState(serverID) { $0.isRefreshing = false }
                    }
                case .failure(let serverID, let message, let outcome):
                    updateServerState(serverID) { state in
                        state.lastErrorMessage = message
                        state.isRefreshing = false
                    }
                    recordConnection(outcome, serverID: serverID)
                case .cancelled(let serverID):
                    updateServerState(serverID) { state in
                        state.isRefreshing = false
                    }
                }
            }
        }

        syncAggregateRuntimeState()
    }

    /// pmon blocks for about a second, so per-user sampling runs at most once a minute
    /// however short the refresh interval is.
    private func claimUserUtilizationSample(for serverID: String, now: Date = Date()) -> Bool {
        guard settings.recordsGPUHistory else { return false }
        if let last = lastUserUtilizationSampleAt[serverID],
           now.timeIntervalSince(last) < UserUtilizationSampler.minimumInterval { return false }
        lastUserUtilizationSampleAt[serverID] = now
        return true
    }

    private func loadGPUHistory() async {
        for server in settings.configuredServers {
            do {
                let loaded = try await historyArchive.load(serverID: server.id, fingerprint: server.connectionFingerprint)
                guard self.server(for: server.id)?.connectionFingerprint == server.connectionFingerprint else { continue }
                if !loaded.isEmpty { gpuHistory[server.id] = loaded }
            } catch {
                gpuHistoryErrors[server.id] = error.localizedDescription
            }
        }
    }

    private func recordGPUHistory(_ snapshot: GPUSnapshot, userUtilization: [Int: [String: Double]]?, server: ServerConfig) async {
        do {
            let recorded = try await historyArchive.record(
                snapshot, users: userUtilization, serverID: server.id, fingerprint: server.connectionFingerprint)
            guard self.server(for: server.id)?.connectionFingerprint == server.connectionFingerprint else { return }
            if let recorded { gpuHistory[server.id] = recorded }
            if gpuHistoryErrors[server.id] != nil { gpuHistoryErrors[server.id] = nil }
        } catch {
            gpuHistoryErrors[server.id] = error.localizedDescription
        }
    }

    /// Removes every saved history file and the loaded charts. Recording, if on,
    /// starts again from the next minute.
    func deleteGPUHistory() async {
        await historyArchive.deleteAll()
        gpuHistory = [:]
        gpuHistoryErrors = [:]
    }

    /// Saves the partial minute so a normal quit loses nothing.
    func flushGPUHistory() async {
        await historyArchive.flush()
    }

    /// Derives a transfer rate by comparing the newest counters with the previous sample.
    ///
    /// The previous sample stays the baseline for intervals that are too short (a manual refresh
    /// right after a scheduled poll, for example), so the shown rate is never measured over a few
    /// milliseconds, and it is dropped for intervals that are too long (sleep, paused polling).
    private func updateNetworkUsage(for serverID: String, sample: NetworkSample?) -> NetworkUsage? {
        guard let sample else {
            networkSamples.removeValue(forKey: serverID)
            return nil
        }

        let previousSample = networkSamples[serverID]

        if let previousSample {
            let interval = sample.takenAt.timeIntervalSince(previousSample.takenAt)
            if interval <= 0 || interval >= Self.minimumNetworkSampleInterval {
                networkSamples[serverID] = sample
            }
        } else {
            networkSamples[serverID] = sample
        }

        let maximumInterval = max(60, Double(settings.pollIntervalSeconds) * 4)
        return NetworkUsageEvaluator.usage(
            previous: previousSample,
            current: sample,
            maximumInterval: maximumInterval
        )
    }

    private static let minimumNetworkSampleInterval: TimeInterval = 1

    private func updateCPUUsage(for serverID: String, sample: HostCPUSample?) -> Int? {
        guard let sample else {
            cpuSamples.removeValue(forKey: serverID)
            return nil
        }
        let previous = cpuSamples[serverID]
        if let previous {
            let interval = sample.takenAt.timeIntervalSince(previous.takenAt)
            if interval <= 0 || interval >= 1 || sample.bootTime != previous.bootTime {
                cpuSamples[serverID] = sample
            }
        } else {
            cpuSamples[serverID] = sample
        }
        return CPUUsageEvaluator.usage(previous: previous, current: sample,
                                       maximumInterval: max(60, Double(settings.pollIntervalSeconds) * 4))
    }

    private func persistSettings() {
        do {
            let data = try JSONEncoder().encode(settings)
            userDefaults.set(data, forKey: settingsKey)
        } catch {
            lastErrorMessage = t("Failed to save settings: %@", error.localizedDescription)
        }
    }

    private func persistWatchedProcesses() {
        do {
            let data = try JSONEncoder().encode(watchedProcesses)
            userDefaults.set(data, forKey: watchedProcessesKey)
        } catch {
            lastErrorMessage = t("Failed to save watches: %@", error.localizedDescription)
        }
    }

    private func persistWatchedIdleGPUs() {
        do {
            let data = try JSONEncoder().encode(watchedIdleGPUs)
            userDefaults.set(data, forKey: watchedIdleGPUsKey)
        } catch {
            lastErrorMessage = t("Failed to save GPU idle watches: %@", error.localizedDescription)
        }
    }

    private func persistNotificationHistory() {
        do {
            let data = try JSONEncoder().encode(notificationHistory)
            userDefaults.set(data, forKey: notificationHistoryKey)
        } catch {
            lastErrorMessage = t("Failed to save notification history: %@", error.localizedDescription)
        }
    }

    private func hasSavedPasswordHint(for server: ServerConfig) -> Bool {
        userDefaults.bool(forKey: passwordStoredHintKey(for: server.id))
            || (server.allowsLegacyPasswordFallback && userDefaults.bool(forKey: passwordStoredHintKey))
    }

    private func migrateSavedPasswordHintIfNeeded(for server: ServerConfig) -> Bool {
        guard server.sshAuthenticationMode == .passwordBased else { return false }
        guard !hasSavedPasswordHint(for: server) else { return true }

        let hasPassword = passwordStore.hasPasswordWithoutPrompt(account: server.keychainAccount)
            || shouldUseLegacyPasswordFallback(for: server) && passwordStore.hasPasswordWithoutPrompt()
        if hasPassword {
            userDefaults.set(true, forKey: passwordStoredHintKey(for: server.id))
        }
        return hasPassword
    }

    private func passwordStoredHintKey(for serverID: String) -> String {
        passwordStoredHintPrefix + serverID
    }

    private func currentSessionPassword(for serverID: String) -> String {
        guard server(for: serverID)?.sshAuthenticationMode == .passwordBased else { return "" }
        return unlockedSSHPasswords[serverID] ?? ""
    }

    private func loadPassword(for server: ServerConfig) throws -> String {
        let serverPassword = try passwordStore.loadPassword(account: server.keychainAccount)
        if !serverPassword.isEmpty {
            return serverPassword
        }

        guard shouldUseLegacyPasswordFallback(for: server) else {
            return ""
        }

        let legacyPassword = try passwordStore.loadPassword()
        if !legacyPassword.isEmpty {
            try? passwordStore.savePassword(legacyPassword, account: server.keychainAccount)
            userDefaults.set(true, forKey: passwordStoredHintKey(for: server.id))
        }
        return legacyPassword
    }

    private func shouldUseLegacyPasswordFallback(for server: ServerConfig) -> Bool {
        server.allowsLegacyPasswordFallback
    }

    private func synchronizedPasswordSessionState(for server: ServerConfig) -> SSHPasswordSessionState {
        switch server.sshAuthenticationMode {
        case .keyBased:
            unlockedSSHPasswords.removeValue(forKey: server.id)
            return .notRequired
        case .passwordBased:
            if !(unlockedSSHPasswords[server.id] ?? "").isEmpty {
                return .unlocked
            }
            if hasSavedPasswordHint(for: server) || migrateSavedPasswordHintIfNeeded(for: server) {
                return .locked
            }
            return .missing
        }
    }

    private func missingPasswordSessionMessage() -> String {
        t("Open Settings and unlock the saved SSH password to resume password-based polling.")
    }

    private func appendNotificationHistory(_ entry: NotificationHistoryEntry) {
        let cutoff = Date().addingTimeInterval(-(7 * 24 * 3600))
        notificationHistory.append(entry)
        notificationHistory.removeAll { $0.timestamp < cutoff }
        if notificationHistory.count > 200 {
            notificationHistory = Array(notificationHistory.suffix(200))
        }
        persistNotificationHistory()
    }

    private func refreshProcessDetails(for gpuID: Int, on serverID: String) async {
        guard let server = server(for: serverID) else { return }
        guard server.isPollable else { return }

        let scopedKey = scopedGPUKey(serverID: serverID, gpuID: gpuID)
        guard !loadingProcessDetailGPUIds.contains(scopedKey) else { return }

        loadingProcessDetailGPUIds.insert(scopedKey)

        defer {
            loadingProcessDetailGPUIds.remove(scopedKey)
        }

        if server.sshAuthenticationMode == .passwordBased && currentSessionPassword(for: serverID).isEmpty {
            updateServerState(serverID) { state in
                state.lastErrorMessage = missingPasswordSessionMessage()
            }
            syncAggregateRuntimeState()
            return
        }

        do {
            let password = currentSessionPassword(for: serverID)
            guard let currentSnapshot = serverState(for: serverID)?.snapshot else {
                syncAggregateRuntimeState()
                return
            }
            guard let currentGPU = currentSnapshot.gpus.first(where: { $0.id == gpuID }) else {
                syncAggregateRuntimeState()
                return
            }
            guard !currentGPU.processes.isEmpty else {
                syncAggregateRuntimeState()
                return
            }

            let enrichedProcesses = try await fetcher.fetchProcessDetails(
                settings: server.connectionSettings(from: settings),
                processes: currentGPU.processes,
                password: password.isEmpty ? nil : password
            )
            applyProcessDetails(enrichedProcesses, on: serverID)
            updateServerState(serverID) { state in
                state.lastErrorMessage = nil
            }
            syncAggregateRuntimeState()
        } catch is CancellationError {
            return
        } catch {
            updateServerState(serverID) { state in
                state.lastErrorMessage = t("Failed to load process details: %@", error.localizedDescription)
            }
            syncAggregateRuntimeState()
        }
    }

    /// A poll may replace the snapshot while details are loading. Keep the current
    /// process list and only fill in owners and commands for processes still running,
    /// as the iOS app does.
    private func applyProcessDetails(_ processes: [GPUProcessReading], on serverID: String) {
        guard let currentSnapshot = serverState(for: serverID)?.snapshot else { return }
        updateServerState(serverID) { state in
            state.snapshot = currentSnapshot.applyingResolvedProcessMetadata(processes)
        }
    }

    private func toggleExitWatchTask(for process: GPUProcessReading, on gpu: GPUReading, serverID: String) async {
        guard let server = server(for: serverID) else { return }

        if let existingIndex = watchedProcesses.firstIndex(where: { $0.matches(process) && $0.connectionFingerprint == server.connectionFingerprint }) {
            let removedWatch = watchedProcesses.remove(at: existingIndex)
            persistWatchedProcesses()
            noticeMessage = t("Process exit alert disabled.")
            appendNotificationHistory(NotificationHistoryEntry(kind: .watchRemoved, watch: removedWatch))
            return
        }

        guard notificationManager.isSupportedEnvironment else {
            notificationPermissionState = .unsupported
            noticeMessage = t("Process exit alerts are available only when running the bundled app (.app).")
            return
        }

        let isAuthorized = await notificationManager.requestAuthorizationIfNeeded()
        notificationPermissionState = await notificationManager.authorizationStatus()
        guard isAuthorized else {
            noticeMessage = t("Process exit alert could not be enabled because macOS notification permission is missing.")
            return
        }

        let newWatch = ProcessExitWatch(server: server, gpu: gpu, process: process)
        watchedProcesses.append(newWatch)
        watchedProcesses.sort { lhs, rhs in
            if lhs.connectionLabel == rhs.connectionLabel {
                if lhs.gpuIndex == rhs.gpuIndex {
                    return lhs.pid < rhs.pid
                }

                return lhs.gpuIndex < rhs.gpuIndex
            }

            return lhs.connectionLabel.localizedCaseInsensitiveCompare(rhs.connectionLabel) == .orderedAscending
        }
        persistWatchedProcesses()
        noticeMessage = t("Process exit alert enabled.")
        appendNotificationHistory(NotificationHistoryEntry(kind: .watchAdded, watch: newWatch))
    }

    private func toggleIdleWatchTask(for gpu: GPUReading, serverID: String) async {
        guard let server = server(for: serverID) else { return }

        if let existingIndex = watchedIdleGPUs.firstIndex(where: { $0.connectionFingerprint == server.connectionFingerprint && $0.matches(gpu) }) {
            let removedWatch = watchedIdleGPUs.remove(at: existingIndex)
            idleWatchTrackingStates.removeValue(forKey: removedWatch.id)
            persistWatchedIdleGPUs()
            noticeMessage = t("GPU idle alert disabled.")
            appendNotificationHistory(NotificationHistoryEntry(kind: .idleWatchRemoved, idleWatch: removedWatch))
            return
        }

        guard notificationManager.isSupportedEnvironment else {
            notificationPermissionState = .unsupported
            noticeMessage = t("GPU idle alerts are available only when running the bundled app (.app).")
            return
        }

        let isAuthorized = await notificationManager.requestAuthorizationIfNeeded()
        notificationPermissionState = await notificationManager.authorizationStatus()
        guard isAuthorized else {
            noticeMessage = t("GPU idle alert could not be enabled because macOS notification permission is missing.")
            return
        }

        let newWatch = GPUIdleWatch(server: server, gpu: gpu)
        watchedIdleGPUs.append(newWatch)
        watchedIdleGPUs.sort { lhs, rhs in
            if lhs.connectionLabel == rhs.connectionLabel {
                return lhs.gpuIndex < rhs.gpuIndex
            }

            return lhs.connectionLabel.localizedCaseInsensitiveCompare(rhs.connectionLabel) == .orderedAscending
        }
        if gpu.isIdle(memoryThresholdMB: settings.idleMemoryThresholdMB) {
            idleWatchTrackingStates[newWatch.id] = GPUIdleWatchTrackingState(idleSince: serverState(for: serverID)?.snapshot?.takenAt ?? Date())
        }
        persistWatchedIdleGPUs()
        noticeMessage = t("GPU idle alert enabled.")
        appendNotificationHistory(
            NotificationHistoryEntry(
                kind: .idleWatchAdded,
                idleWatch: newWatch,
                detail: t("Idle %@s · <=%@MB", settings.idleNotificationSeconds, settings.idleMemoryThresholdMB)
            )
        )
    }

    private func evaluateWatchedProcesses(using snapshot: GPUSnapshot, server: ServerConfig, password: String?) async {
        let matchingWatches = watchedProcesses.filter { $0.connectionFingerprint == server.connectionFingerprint }
        guard !matchingWatches.isEmpty else { return }

        let visibleProcesses = snapshot.gpus.flatMap(\.processes)
        let hiddenWatches = matchingWatches.filter { watch in
            !visibleProcesses.contains(where: watch.matches(_:))
        }
        guard !hiddenWatches.isEmpty else { return }

        do {
            let remoteStatuses = try await fetcher.fetchProcessStatuses(
                settings: server.connectionSettings(from: settings),
                pids: hiddenWatches.map(\.pid),
                password: password
            )
            let exitedWatches = ProcessExitWatchEvaluator.exitedWatches(
                watches: hiddenWatches,
                visibleProcesses: visibleProcesses,
                remoteStatuses: remoteStatuses
            )

            guard !exitedWatches.isEmpty else { return }

            var notifiedProcesses = [String]()

            for watch in exitedWatches {
                let didSchedule = await notificationManager.sendExitNotification(for: watch)
                if didSchedule {
                    notifiedProcesses.append(watch.displayProcessName)
                    appendNotificationHistory(NotificationHistoryEntry(kind: .exitNotificationScheduled, watch: watch))
                }
            }

            let exitedWatchIDs = Set(exitedWatches.map(\.id))
            watchedProcesses.removeAll { exitedWatchIDs.contains($0.id) }
            persistWatchedProcesses()

            if notifiedProcesses.isEmpty {
                noticeMessage = t("A process exit was detected, but scheduling the macOS notification failed.")
            } else if notifiedProcesses.count == 1 {
                noticeMessage = t("Sent an exit alert for %@.", notifiedProcesses[0])
            } else {
                noticeMessage = t("Sent exit alerts for %@ processes.", notifiedProcesses.count)
            }
        } catch {
            return
        }
    }

    private func evaluateWatchedIdleGPUs(using snapshot: GPUSnapshot, server: ServerConfig) async {
        let matchingWatches = watchedIdleGPUs.filter { $0.connectionFingerprint == server.connectionFingerprint }
        let watchedIDs = Set(watchedIdleGPUs.map(\.id))
        idleWatchTrackingStates = idleWatchTrackingStates.filter { watchedIDs.contains($0.key) }

        guard !matchingWatches.isEmpty else { return }

        var notifiedGPUIndices = [Int]()
        var failedNotificationGPUIndices = [Int]()

        for watch in matchingWatches {
            guard let gpu = snapshot.gpus.first(where: watch.matches(_:)) else {
                idleWatchTrackingStates.removeValue(forKey: watch.id)
                continue
            }

            var trackingState = idleWatchTrackingStates[watch.id] ?? GPUIdleWatchTrackingState()
            guard let idleDuration = trackingState.record(
                isIdle: gpu.isIdle(memoryThresholdMB: settings.idleMemoryThresholdMB),
                at: snapshot.takenAt,
                maximumGap: GPUIdleWatchTrackingState.maximumSampleGap(pollIntervalSeconds: settings.pollIntervalSeconds)
            ) else {
                idleWatchTrackingStates[watch.id] = trackingState
                continue
            }

            let threshold = TimeInterval(settings.idleNotificationSeconds)

            guard idleDuration >= threshold, !trackingState.hasHandledCurrentIdleStretch else {
                idleWatchTrackingStates[watch.id] = trackingState
                continue
            }

            let didSchedule = await notificationManager.sendIdleNotification(
                for: watch,
                idleDurationSeconds: Int(idleDuration.rounded()),
                memoryUsedMB: gpu.memoryUsedMB
            )
            // Only a delivered alert ends the stretch; a failed one is tried again next poll.
            trackingState.hasHandledCurrentIdleStretch = didSchedule
            let reportsFailure = !didSchedule && !trackingState.hasReportedFailedAlert
            if !didSchedule { trackingState.hasReportedFailedAlert = true }
            idleWatchTrackingStates[watch.id] = trackingState

            if didSchedule {
                notifiedGPUIndices.append(watch.gpuIndex)
                appendNotificationHistory(
                    NotificationHistoryEntry(
                        kind: .idleNotificationScheduled,
                        idleWatch: watch,
                        detail: t("Idle %@s · %@MB", Int(idleDuration.rounded()), gpu.memoryUsedMB)
                    )
                )
            } else if reportsFailure {
                failedNotificationGPUIndices.append(watch.gpuIndex)
            }
        }

        if !notifiedGPUIndices.isEmpty {
            if notifiedGPUIndices.count == 1, let gpuIndex = notifiedGPUIndices.first {
                noticeMessage = t("Sent a GPU idle alert for %@ GPU %@.", server.displayName, gpuIndex)
            } else {
                noticeMessage = t("Sent GPU idle alerts for %@ GPUs.", notifiedGPUIndices.count)
            }
        } else if !failedNotificationGPUIndices.isEmpty {
            noticeMessage = t("A GPU idle state was detected, but scheduling the macOS notification failed.")
        }
    }

    private func reconcileServerStates(previousServerStates: [String: ServerRuntimeState], resetsRefreshState: Bool) {
        serverStates = settings.configuredServers.map { server in
            var state = previousServerStates[server.id] ?? ServerRuntimeState(
                server: server,
                lastErrorMessage: initialStatusMessage(for: server),
                passwordSessionState: Self.initialPasswordSessionState(
                    for: server,
                    passwordStore: passwordStore,
                    userDefaults: userDefaults,
                    allowLegacyPasswordFallback: server.allowsLegacyPasswordFallback
                ),
                detectedSSHUsername: Self.detectedSSHUsername(for: server)
            )

            let connectionChanged = state.server.connectionFingerprint != server.connectionFingerprint
            if resetsRefreshState && state.server.hostCommand != server.hostCommand {
                cpuSamples.removeValue(forKey: server.id)
                networkSamples.removeValue(forKey: server.id)
                state.snapshot?.hostCPU = nil
                state.snapshot?.hostCPUSample = nil
                state.snapshot?.hostMemory = nil
                state.snapshot?.networkSample = nil
                state.networkUsage = nil
            }
            if state.server.isEnabled != server.isEnabled {
                cpuSamples.removeValue(forKey: server.id)
                networkSamples.removeValue(forKey: server.id)
            }
            state.update(to: server)
            let username = Self.detectedSSHUsername(for: server)
            // A different owner needs its own `id -u` lookup on the next refresh.
            if username != state.detectedSSHUsername { state.detectedSSHUserID = nil }
            state.detectedSSHUsername = username
            state.passwordSessionState = synchronizedPasswordSessionState(for: server)

            if connectionChanged {
                gpuHistory[server.id] = nil
                gpuHistoryErrors[server.id] = nil
                lastUserUtilizationSampleAt.removeValue(forKey: server.id)
                state.snapshot = nil
                state.networkUsage = nil
                state.detectedSSHUserID = nil
                state.lastErrorMessage = initialStatusMessage(for: server)
                unlockedSSHPasswords.removeValue(forKey: server.id)
                networkSamples.removeValue(forKey: server.id)
                cpuSamples.removeValue(forKey: server.id)
            } else if state.passwordSessionState == .notRequired && state.lastErrorMessage == missingPasswordSessionMessage() {
                state.lastErrorMessage = nil
            }

            if resetsRefreshState {
                state.isRefreshing = false
            }
            return state
        }
    }

    private func reconcileWatchesWithCurrentServers() {
        let validFingerprints = Set(settings.configuredServers.map(\.connectionFingerprint))
        let oldProcessCount = watchedProcesses.count
        let oldIdleCount = watchedIdleGPUs.count

        watchedProcesses.removeAll { !validFingerprints.contains($0.connectionFingerprint) }
        watchedIdleGPUs.removeAll { !validFingerprints.contains($0.connectionFingerprint) }

        if watchedProcesses.count != oldProcessCount {
            persistWatchedProcesses()
        }

        if watchedIdleGPUs.count != oldIdleCount {
            persistWatchedIdleGPUs()
        }

        let watchedIdleIDs = Set(watchedIdleGPUs.map(\.id))
        idleWatchTrackingStates = idleWatchTrackingStates.filter { watchedIdleIDs.contains($0.key) }
    }

    /// Runs on every server's refresh. Assigning an unchanged value to a published
    /// property still notifies every observer, so only changed values are set.
    private func syncAggregateRuntimeState() {
        setIfChanged(\.isRefreshing, serverStates.contains { $0.isRefreshing })
        setIfChanged(\.detectedSSHUsername, serverStates.first?.detectedSSHUsername)
        setIfChanged(\.passwordSessionState, serverStates.first?.passwordSessionState ?? .notRequired)
        setIfChanged(\.snapshot, aggregateSnapshot())

        let errorMessage: String?
        if !settings.isConfigured {
            errorMessage = t("Enter an SSH target to start polling.")
        } else if settings.pollableServers.isEmpty {
            errorMessage = t("Enable at least one configured server to start polling.")
        } else {
            errorMessage = serverStates.first(where: { $0.lastErrorMessage != nil })?.lastErrorMessage
        }
        setIfChanged(\.lastErrorMessage, errorMessage)
    }

    private func setIfChanged<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<NVBeaconStore, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    private func aggregateSnapshot() -> GPUSnapshot? {
        let snapshots = serverStates.compactMap(\.snapshot)
        guard !snapshots.isEmpty else { return nil }

        let latestDate = snapshots.compactMap(\.takenAt).max() ?? Date()
        return GPUSnapshot(
            takenAt: latestDate,
            gpus: snapshots.flatMap(\.gpus)
        )
    }

    private func stateIndex(for serverID: String) -> Int? {
        serverStates.firstIndex { $0.id == serverID }
    }

    private func serverState(for serverID: String) -> ServerRuntimeState? {
        guard let index = stateIndex(for: serverID) else { return nil }
        return serverStates[index]
    }

    private func server(for serverID: String) -> ServerConfig? {
        serverState(for: serverID)?.server
    }

    private func updateServerState(_ serverID: String, _ update: (inout ServerRuntimeState) -> Void) {
        guard let index = stateIndex(for: serverID) else { return }
        update(&serverStates[index])
    }

    private func scopedGPUKey(serverID: String, gpuID: Int) -> String {
        "\(serverID):\(gpuID)"
    }

    private static func loadSettings(from userDefaults: UserDefaults) -> AppSettings {
        guard
            let data = userDefaults.data(forKey: "nvbeacon.settings"),
            let settings = try? JSONDecoder().decode(AppSettings.self, from: data)
        else {
            return AppSettings()
        }

        return settings.normalized()
    }

    private static func detectedSSHUsername(for server: ServerConfig) -> String? {
        server.detectedSSHUsername()
    }

    private static func loadWatchedProcesses(from userDefaults: UserDefaults) -> [ProcessExitWatch] {
        guard
            let data = userDefaults.data(forKey: "nvbeacon.process_exit_watches"),
            let watches = try? JSONDecoder().decode([ProcessExitWatch].self, from: data)
        else {
            return []
        }

        return watches
    }

    private static func loadWatchedIdleGPUs(from userDefaults: UserDefaults) -> [GPUIdleWatch] {
        guard
            let data = userDefaults.data(forKey: "nvbeacon.gpu_idle_watches"),
            let watches = try? JSONDecoder().decode([GPUIdleWatch].self, from: data)
        else {
            return []
        }

        return watches
    }

    private static func loadNotificationHistory(from userDefaults: UserDefaults) -> [NotificationHistoryEntry] {
        guard
            let data = userDefaults.data(forKey: "nvbeacon.notification_history"),
            let history = try? JSONDecoder().decode([NotificationHistoryEntry].self, from: data)
        else {
            return []
        }

        return history
    }

    private static func initialServerStates(
        for settings: AppSettings,
        passwordStore: SSHPasswordStore,
        userDefaults: UserDefaults
    ) -> [ServerRuntimeState] {
        settings.configuredServers.map { server in
            ServerRuntimeState(
                server: server,
                lastErrorMessage: initialStatusMessage(for: server, language: settings.resolvedLanguage),
                passwordSessionState: initialPasswordSessionState(
                    for: server,
                    passwordStore: passwordStore,
                    userDefaults: userDefaults,
                    allowLegacyPasswordFallback: server.allowsLegacyPasswordFallback
                ),
                detectedSSHUsername: detectedSSHUsername(for: server)
            )
        }
    }

    private static func initialPasswordSessionState(
        for server: ServerConfig,
        passwordStore: SSHPasswordStore,
        userDefaults: UserDefaults,
        allowLegacyPasswordFallback: Bool
    ) -> SSHPasswordSessionState {
        guard server.sshAuthenticationMode == .passwordBased else {
            return .notRequired
        }

        let hasServerHint = userDefaults.bool(forKey: "nvbeacon.password_saved_hint.\(server.id)")
        let hasLegacyHint = allowLegacyPasswordFallback && userDefaults.bool(forKey: "nvbeacon.password_saved_hint")
        let hasPassword = passwordStore.hasPasswordWithoutPrompt(account: server.keychainAccount)
            || allowLegacyPasswordFallback && passwordStore.hasPasswordWithoutPrompt()

        if hasServerHint || hasLegacyHint || hasPassword {
            userDefaults.set(true, forKey: "nvbeacon.password_saved_hint.\(server.id)")
            return .locked
        }

        return .missing
    }

    private func initialStatusMessage(for server: ServerConfig) -> String? {
        Self.initialStatusMessage(for: server, language: language)
    }

    private static func initialStatusMessage(for server: ServerConfig, language: AppInterfaceLanguage) -> String? {
        guard server.isConfigured else { return nil }

        if !server.isEnabled {
            return nil
        }

        if server.sshAuthenticationMode == .passwordBased {
            return language.text("Open Settings and unlock the saved SSH password to resume password-based polling.")
        }

        return nil
    }

    private static func initialStatusMessage(for states: [ServerRuntimeState], language: AppInterfaceLanguage) -> String? {
        if states.contains(where: { $0.server.isPollable }) {
            return states.first(where: { $0.lastErrorMessage != nil })?.lastErrorMessage
        }

        return language.text("Enable at least one configured server to start polling.")
    }
}

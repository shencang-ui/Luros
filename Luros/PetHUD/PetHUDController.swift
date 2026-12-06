import CAppXPC
import Foundation
import LurosCore
import LurosProtocol

extension Notification.Name {
    static let lurosPetHUDDidChange = Notification.Name("com.fluoxetine.luros.pethud.didChange")
}

/// Lifecycle strategies selectable in Settings ▸ Desktop Pet.
enum PetHUDLifecycleMode: Int, CaseIterable, Sendable {
    /// Stays alive even after app termination and automatically resumes on launch.
    case independent = 0
    /// Stays alive when backgrounded, but stops when Luros is terminated from app switcher.
    case exitWithApp = 1
    /// Appears automatically only while at least one conversation is working/waiting.
    case activeTasksOnly = 2
    /// Only started/stopped manually from Settings or the HUD menu.
    case manualOnly = 3

    var title: String {
        switch self {
        case .independent: String(localized: "Always Keep Alive")
        case .exitWithApp: String(localized: "Stop When App Closes")
        case .activeTasksOnly: String(localized: "Only During Active Tasks")
        case .manualOnly: String(localized: "Manual Only")
        }
    }

    var subtitle: String {
        switch self {
        case .independent: String(localized: "Survives closing Luros and resumes automatically on launch.")
        case .exitWithApp: String(localized: "Runs across other apps, and closes if you swipe Luros away.")
        case .activeTasksOnly: String(localized: "Shows while conversations are busy and hides after all turn idle.")
        case .manualOnly: String(localized: "Starts and stops only when you toggle it.")
        }
    }
}

/// Bubble visibility policies selectable in Settings ▸ Desktop Pet.
enum PetHUDBubbleMode: Int, CaseIterable, Sendable {
    case smartTap = 0
    case manualOnly = 1
    case tapAutoHide = 2
    case alwaysWorking = 3

    var title: String {
        switch self {
        case .smartTap: String(localized: "Tap Toggle + Urgent Alerts")
        case .manualOnly: String(localized: "Tap Toggle Only")
        case .tapAutoHide: String(localized: "Tap Show + Auto-Hide")
        case .alwaysWorking: String(localized: "Always Show While Busy")
        }
    }

    var subtitle: String {
        switch self {
        case .smartTap: String(localized: "Tap to toggle, and automatically flash approvals, completions, or errors.")
        case .manualOnly: String(localized: "Shows or hides only when you tap the pet.")
        case .tapAutoHide: String(localized: "Tap to show and automatically fold away after a few seconds.")
        case .alwaysWorking: String(localized: "Remains visible while sessions are running and hides when idle.")
        }
    }
}

/// Single-tap actions selectable in Settings ▸ Desktop Pet.
enum PetHUDTapAction: Int, CaseIterable, Sendable {
    case toggleBubble = 0
    case openMenu = 1
    case openLuros = 2
    case toggleDock = 3

    var title: String {
        switch self {
        case .toggleBubble: String(localized: "Toggle Bubble")
        case .openMenu: String(localized: "Quick Menu")
        case .openLuros: String(localized: "Open Luros")
        case .toggleDock: String(localized: "Dock / Undock")
        }
    }
}

enum PetHUDState: Equatable, Sendable {
    case stopped
    case starting
    case stopping
    case running
    case error
}

/// Coordinates the background `--pet-hud` / `--pet-hud-touch` child process from the app UI.
@MainActor
final class PetHUDController {
    static let shared = PetHUDController()

    private enum Keys {
        static let enabled = "petHUD.enabled"
        static let interactive = "petHUD.interactive"
        static let lifecycle = "petHUD.lifecycle"
        static let showInApp = "petHUD.showInApp"
    }

    private var appInForeground = true

    private(set) var state: PetHUDState = .stopped
    private(set) var statusText: String = String(localized: "Off")
    private(set) var settings: LPSettings
    private(set) var avatarID: String

    var isEnabled: Bool {
        get {
            CFPreferencesAppSynchronize("com.fluoxetine.luros" as CFString)
            return UserDefaults.standard.bool(forKey: Keys.enabled)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.enabled)
            CFPreferencesAppSynchronize("com.fluoxetine.luros" as CFString)
        }
    }

    var interactive: Bool {
        get {
            if UserDefaults.standard.object(forKey: Keys.interactive) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Keys.interactive)
        }
        set { UserDefaults.standard.set(newValue, forKey: Keys.interactive) }
    }

    var lifecycleMode: PetHUDLifecycleMode {
        get {
            PetHUDLifecycleMode(rawValue: UserDefaults.standard.integer(forKey: Keys.lifecycle)) ?? .independent
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Keys.lifecycle)
            notifyChanged()
        }
    }

    var showInApp: Bool {
        get {
            UserDefaults.standard.bool(forKey: Keys.showInApp)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Keys.showInApp)
            syncInAppSuppression()
            notifyChanged()
        }
    }

    var bubbleMode: PetHUDBubbleMode {
        get {
            PetHUDBubbleMode(rawValue: Int(settings.bubbleMode)) ?? .smartTap
        }
        set {
            var next = settings
            next.bubbleMode = Double(newValue.rawValue)
            updateSettings(next, mask: LPFieldMask.bubbleMode.rawValue)
        }
    }

    var idleOpacity: Double {
        get { settings.idleOpacity }
        set {
            var next = settings
            next.idleOpacity = newValue
            updateSettings(next, mask: LPFieldMask.idleOpacity.rawValue)
        }
    }

    var edgeDocking: Bool {
        get { settings.edgeDocking >= 0.5 }
        set {
            var next = settings
            next.edgeDocking = newValue ? 1.0 : 0.0
            updateSettings(next, mask: LPFieldMask.edgeDocking.rawValue)
        }
    }

    var lockPosition: Bool {
        get { settings.lockPosition >= 0.5 }
        set {
            var next = settings
            next.lockPosition = newValue ? 1.0 : 0.0
            updateSettings(next, mask: LPFieldMask.lockPosition.rawValue)
        }
    }

    var tapAction: PetHUDTapAction {
        get { PetHUDTapAction(rawValue: Int(settings.tapAction)) ?? .toggleBubble }
        set {
            var next = settings
            next.tapAction = Double(newValue.rawValue)
            updateSettings(next, mask: LPFieldMask.tapAction.rawValue)
        }
    }

    var summaryDetail: String {
        if state == .running {
            return interactive ? String(localized: "On · Interactive") : String(localized: "On · Pass-Through")
        }
        if state == .starting {
            return String(localized: "Starting…")
        }
        return String(localized: "Off")
    }

    private var activeTaskIdleTimer: DispatchWorkItem?
    private var lastActiveCount = 0

    private init() {
        self.settings = LPLoadSettings()
        self.avatarID = LPLoadAvatarID()
        refresh()
    }

    func restoreOnLaunchIfNeeded() {
        ensureRunningIfEnabled()
    }

    func ensureRunningIfEnabled() {
        let shouldAutoRun = isEnabled && (lifecycleMode == .independent || lifecycleMode == .exitWithApp)
        guard shouldAutoRun else {
            refresh()
            return
        }
        guard state != .starting && state != .stopping else { return }
        DispatchQueue.global(qos: .utility).async {
            var report = LPReport()
            let ok = LPSendQuery(&report) && report.contextID != 0
            DispatchQueue.main.async {
                if ok {
                    self.state = .running
                    self.settings = report.settings
                    self.statusText = report.interactive != 0
                        ? String(localized: "Running · Interactive")
                        : String(localized: "Running · Pass-Through")
                    self.avatarID = LPLoadAvatarID()
                    self.syncInAppSuppression()
                    self.notifyChanged()
                } else if self.isEnabled && self.state != .starting && self.state != .stopping {
                    self.start()
                }
            }
        }
    }

    func handleAppForegroundChanged(_ inForeground: Bool) {
        appInForeground = inForeground
        syncInAppSuppression()
    }

    private func syncInAppSuppression() {
        let suppressedValue: Double = (appInForeground && !showInApp) ? 1.0 : 0.0
        var next = settings
        next.suppressed = suppressedValue
        settings = next
        guard state == .running else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var report = LPReport()
            _ = LPSendApply(next, LPFieldMask.suppressed.rawValue, &report)
        }
    }

    func handleAppTerminate() {
        if lifecycleMode == .exitWithApp {
            writeDesiredState(enabled: false, interactive: interactive)
            _ = LPSendStop()
        }
    }

    func handleActiveWorkCountChanged(_ activeCount: Int) {
        let previous = lastActiveCount
        lastActiveCount = activeCount
        guard lifecycleMode == .activeTasksOnly else { return }

        if activeCount > 0 {
            activeTaskIdleTimer?.cancel()
            activeTaskIdleTimer = nil
            if state == .stopped {
                start()
            }
        } else if previous > 0 || state == .running {
            activeTaskIdleTimer?.cancel()
            let item = DispatchWorkItem { [weak self] in
                guard let self, self.lifecycleMode == .activeTasksOnly, self.lastActiveCount == 0 else { return }
                self.stop()
            }
            activeTaskIdleTimer = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0, execute: item)
        }
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        writeDesiredState(enabled: enabled, interactive: interactive)
        if enabled {
            start()
        } else {
            stop()
        }
    }

    func setInteractive(_ next: Bool) {
        guard interactive != next else { return }
        interactive = next
        if isEnabled {
            writeDesiredState(enabled: true, interactive: next)
        }
        if state == .running || state == .error {
            restart()
        } else {
            notifyChanged()
        }
    }

    func selectAvatar(_ id: String) {
        avatarID = id
        LPSaveAvatarID(id)
        notifyChanged()
    }

    func resetPosition() {
        let def = LPDefaultSettings()
        var next = settings
        next.x = def.x
        next.y = def.y
        next.edge = 0
        updateSettings(next, mask: LPFieldMask.position.rawValue | LPFieldMask.edge.rawValue)
    }

    func updateSettings(_ updated: LPSettings, mask: UInt32) {
        let clean = LPSanitizeSettings(updated)
        settings = clean
        LPSaveSettings(clean)
        notifyChanged()
        guard state == .running else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            var report = LPReport()
            let ok = LPSendApply(clean, mask, &report)
            DispatchQueue.main.async {
                if ok {
                    self.settings = report.settings
                    self.notifyChanged()
                } else {
                    self.refresh()
                }
            }
        }
    }

    func reloadAppearanceIfRunning() {
        avatarID = LPLoadAvatarID()
        notifyChanged()
        guard state == .running else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = LPSendReloadAppearance()
        }
    }

    func start() {
        runLifecycleCommand(stopFirst: false, startAfter: true)
    }

    func stop() {
        runLifecycleCommand(stopFirst: true, startAfter: false)
    }

    func restart() {
        runLifecycleCommand(stopFirst: true, startAfter: true)
    }

    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            var report = LPReport()
            let ok = LPSendQuery(&report)
            DispatchQueue.main.async {
                if ok && report.contextID != 0 {
                    self.state = .running
                    self.settings = report.settings
                    self.statusText = report.interactive != 0
                        ? String(localized: "Running · Interactive")
                        : String(localized: "Running · Pass-Through")
                } else {
                    self.state = .stopped
                    self.statusText = String(localized: "Off")
                }
                self.avatarID = LPLoadAvatarID()
                if self.state == .running {
                    self.syncInAppSuppression()
                }
                self.notifyChanged()
            }
        }
    }

    private func writeDesiredState(enabled: Bool, interactive: Bool) {
        let state = PetHUDDesiredState(
            enabled: enabled,
            interactive: interactive,
            updatedAt: Date().timeIntervalSince1970,
        )
        let url = DataFolder.app.root.appendingPathComponent(PetHUDPaths.desiredStateFileName)
        if let data = try? JSONEncoder().encode(state) {
            try? FileManager.default.createDirectory(at: DataFolder.app.root, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        _ = app_notify_post(PetHUDPaths.controlNotification)
    }

    private func runLifecycleCommand(stopFirst: Bool, startAfter: Bool) {
        guard state != .starting && state != .stopping else { return }
        let wantInteractive = interactive
        let savedSettings = settings
        state = stopFirst && !startAfter ? .stopping : .starting
        statusText = stopFirst && !startAfter ? String(localized: "Stopping…") : String(localized: "Starting…")
        notifyChanged()

        if !startAfter {
            writeDesiredState(enabled: false, interactive: wantInteractive)
        }

        if startAfter {
            Task.detached(priority: .utility) {
                _ = try? await LurosService.app.toolchainStatus()
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            LPSaveSettings(savedSettings)
            if stopFirst {
                var probe = LPReport()
                if LPSendQuery(&probe) {
                    _ = LPSendStop()
                    let deadline = Date().addingTimeInterval(3.0)
                    while Date() < deadline {
                        if !LPSendQuery(&probe) { break }
                        usleep(50_000)
                    }
                }
            }

            if !startAfter {
                DispatchQueue.main.async {
                    self.state = .stopped
                    self.statusText = String(localized: "Off")
                    self.notifyChanged()
                }
                return
            }

            DispatchQueue.main.async {
                self.writeDesiredState(enabled: true, interactive: wantInteractive)
            }

            var report = LPReport()
            if LPSendQuery(&report) && report.contextID != 0 && (report.interactive != 0) == wantInteractive {
                DispatchQueue.main.async {
                    self.state = .running
                    self.settings = report.settings
                    self.statusText = report.interactive != 0
                        ? String(localized: "Running · Interactive")
                        : String(localized: "Running · Pass-Through")
                    self.syncInAppSuppression()
                    self.notifyChanged()
                }
                return
            }

            // Wait briefly for `lurosd-session`'s PetHUDSupervisor to spawn the child outside App coalition.
            let supervisorDeadline = Date().addingTimeInterval(1.2)
            var started = false
            while Date() < supervisorDeadline {
                if LPSendQuery(&report) && report.contextID != 0 && (report.interactive != 0) == wantInteractive {
                    started = true
                    break
                }
                usleep(60_000)
            }

            if started {
                DispatchQueue.main.async {
                    self.state = .running
                    self.settings = report.settings
                    self.statusText = report.interactive != 0
                        ? String(localized: "Running · Interactive")
                        : String(localized: "Running · Pass-Through")
                    self.syncInAppSuppression()
                    self.notifyChanged()
                }
                return
            }

            // Unprivileged fallback: spawn directly from the app process.
            var pid: pid_t = -1
            let spawnErr = LPSpawnHUDProcess(wantInteractive, &pid)
            if spawnErr != 0 {
                DispatchQueue.main.async {
                    self.state = .error
                    self.statusText = String(localized: "Failed to start pet HUD")
                    self.notifyChanged()
                }
                return
            }

            let deadline = Date().addingTimeInterval(4.5)
            while Date() < deadline {
                if LPSendQuery(&report) && report.contextID != 0 {
                    started = true
                    break
                }
                if pid > 0 {
                    var status: Int32 = 0
                    if waitpid(pid, &status, WNOHANG) == pid {
                        pid = -1
                        break
                    }
                }
                usleep(60_000)
            }

            if pid > 0 {
                let child = pid
                DispatchQueue.global(qos: .utility).async {
                    while waitpid(child, nil, 0) < 0 && errno == EINTR {}
                    DispatchQueue.main.async {
                        self.refresh()
                    }
                }
            }

            DispatchQueue.main.async {
                if started {
                    self.state = .running
                    self.settings = report.settings
                    self.statusText = report.interactive != 0
                        ? String(localized: "Running · Interactive")
                        : String(localized: "Running · Pass-Through")
                    self.syncInAppSuppression()
                } else {
                    self.state = .error
                    self.statusText = String(localized: "Pet HUD failed to initialize window context")
                }
                self.notifyChanged()
            }
        }
    }

    private func notifyChanged() {
        NotificationCenter.default.post(name: .lurosPetHUDDidChange, object: self)
    }
}

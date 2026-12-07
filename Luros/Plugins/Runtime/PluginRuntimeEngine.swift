import CAppXPC
import Darwin
import Dispatch
import Foundation
import LurosCore
import LurosProtocol

struct PluginPetBridgeSnapshot: Codable, Sendable, Equatable {
    var updatedAt: Double
    var actions: [PluginPetAction]
    var latestBubble: PluginPetBubble?

    static let empty = PluginPetBridgeSnapshot(updatedAt: 0, actions: [], latestBubble: nil)
}

/// Orchestrates all enabled `PluginJSContext` instances, deterministic hook pipelines,
/// dynamic tools, hot reload, ring logs, and desktop pet bridge snapshots.
///
/// Runs either inside the standalone `Luros --plugin-host` mobile process or in-process
/// inside the main app when `lurosd` is absent.
final class PluginRuntimeEngine: @unchecked Sendable {
    static let shared = PluginRuntimeEngine(store: .shared)

    let store: PluginStore
    private let lock = NSLock()
    private var contexts: [String: PluginJSContext] = [:]
    private var logs: [PluginLogEntry] = []
    private let maxLogEntries = 500
    private var latestBubble: PluginPetBubble?
    private var latestPresent: PluginUIPresentDirective?
    private var uiEventObservers: [UUID: @Sendable (String, String, JSONValue) -> Void] = [:]
    private var started = false
    private var screenNotifyToken: Int32 = 0
    private var observingScreen = false
    /// True only inside `Luros --plugin-host`; the app leaves it false so the
    /// in-process engine talks to the executor directly.
    var isStandaloneHost = false
    /// Set by the host server; nil in the app (in-process fallback).
    var nativeBridge: PluginNativeBridge?

    init(store: PluginStore) {
        self.store = store
    }

    var petBridgeURL: URL {
        store.pluginsDirectory.appendingPathComponent("pet-bridge.json")
    }

    var uiSlotsURL: URL {
        store.pluginsDirectory.appendingPathComponent("ui-slots.json")
    }

    var uiTreeURL: URL {
        store.pluginsDirectory.appendingPathComponent("ui-tree.json")
    }

    func startIfNeeded() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        let needScreenObserver = !observingScreen
        observingScreen = true
        lock.unlock()

        if needScreenObserver {
            var token: Int32 = 0
            if notify_register_dispatch(PluginPaths.screenChangedNotification, &token, DispatchQueue.global(qos: .userInitiated), { [weak self] _ in
                self?.broadcastScreenChange()
            }) == NOTIFY_STATUS_OK {
                lock.lock()
                screenNotifyToken = token
                lock.unlock()
            }
        }
        syncWithDisk()
        Task { @MainActor in
            if PluginNativeExecutor.shared.onEvent == nil {
                PluginNativeExecutor.shared.onEvent = { [weak self] pluginID, subID, payload in
                    guard let self else { return }
                    if PluginAppExecutorClient.shared.isConnected {
                        PluginAppExecutorClient.shared.pushEvent(pluginID: pluginID, subID: subID, payload: payload)
                    } else {
                        self.notifyNativeEvent(pluginID: pluginID, subID: subID, payload: payload)
                    }
                }
            }
            PluginNativeExecutor.shared.onLog = { [weak self] pluginID, level, message in
                self?.appendLog(PluginLogEntry(timestamp: Date().timeIntervalSince1970, level: level, pluginID: pluginID, message: message))
            }
        }
    }

    private func broadcastScreenChange() {
        // persisted-read: transient live view-tree mirror written by the app; never written back here.
        guard let data = try? Data(contentsOf: uiTreeURL),
              let snapshot = try? JSONDecoder().decode(PluginScreenTreeSnapshot.self, from: data)
        else { return }
        lock.lock()
        let active = Array(contexts.values)
        lock.unlock()
        for ctx in active {
            ctx.notifyScreenChanged(snapshot)
        }
    }

    func syncWithDisk() {
        let installed = store.installedPlugins()
        let enabledRecords = installed.filter(\.enabled)
        let enabledIDs = Set(enabledRecords.map(\.manifest.id))

        var toDeactivate: [PluginJSContext] = []
        var toActivate: [PluginJSContext] = []

        lock.lock()
        for (id, existing) in contexts where !enabledIDs.contains(id) {
            contexts.removeValue(forKey: id)
            toDeactivate.append(existing)
        }
        for record in enabledRecords {
            let id = record.manifest.id
            if let existing = contexts[id] {
                if existing.record.manifest != record.manifest {
                    contexts.removeValue(forKey: id)
                    toDeactivate.append(existing)
                    let fresh = makeContext(for: record)
                    contexts[id] = fresh
                    toActivate.append(fresh)
                } else if existing.record.config != record.config {
                    existing.updateConfig(record.config)
                }
            } else {
                let fresh = makeContext(for: record)
                contexts[id] = fresh
                toActivate.append(fresh)
            }
        }
        lock.unlock()

        for old in toDeactivate { old.deactivate() }
        for fresh in toActivate { fresh.activate() }

        publishPetBridgeSnapshot()
        publishUISlotsSnapshot()
        notify_post(PluginPaths.changedNotification)
    }

    func reloadAll() {
        let installed = store.installedPlugins()
        var oldContexts: [PluginJSContext] = []
        var newContexts: [PluginJSContext] = []

        lock.lock()
        oldContexts = Array(contexts.values)
        contexts.removeAll()
        for record in installed where record.enabled {
            let ctx = makeContext(for: record)
            contexts[record.manifest.id] = ctx
            newContexts.append(ctx)
        }
        started = true
        lock.unlock()

        for old in oldContexts { old.deactivate() }
        for fresh in newContexts { fresh.activate() }

        publishPetBridgeSnapshot()
        publishUISlotsSnapshot()
        notify_post(PluginPaths.changedNotification)
    }

    /// Re-activates enabled plugins that declare and have been granted the
    /// `native` capability whenever a fresh app executor attaches (for example
    /// after an app restart while `Luros --plugin-host` kept running), so
    /// native hooks, subscriptions, and layers attach automatically.
    @objc dynamic func reloadNativePlugins() {
        let state = store.readState()
        guard state.nativeMasterOn else { return }
        let installed = store.installedPlugins()
        let nativeRecords = installed.filter { record in
            record.enabled
                && (record.manifest.capabilities?.contains("native") == true)
                && (state.entry(for: record.manifest.id)?.nativeGranted == true)
        }
        guard !nativeRecords.isEmpty else { return }

        var oldContexts: [PluginJSContext] = []
        var newContexts: [PluginJSContext] = []

        lock.lock()
        for record in nativeRecords {
            let id = record.manifest.id
            if let existing = contexts.removeValue(forKey: id) {
                oldContexts.append(existing)
            }
            let fresh = makeContext(for: record)
            contexts[id] = fresh
            newContexts.append(fresh)
        }
        started = true
        lock.unlock()

        for old in oldContexts { old.deactivate() }
        for fresh in newContexts { fresh.activate() }

        publishPetBridgeSnapshot()
        publishUISlotsSnapshot()
        notify_post(PluginPaths.changedNotification)
    }

    func reload(pluginID: String) throws -> PluginSummary {
        guard let record = store.pluginRecord(id: pluginID) else {
            throw PluginStoreError.pluginNotFound(pluginID)
        }
        var previous: PluginJSContext?
        var created: PluginJSContext?

        lock.lock()
        previous = contexts.removeValue(forKey: pluginID)
        if record.enabled {
            let ctx = makeContext(for: record)
            contexts[pluginID] = ctx
            created = ctx
        }
        started = true
        lock.unlock()

        previous?.deactivate()
        created?.activate()

        publishPetBridgeSnapshot()
        publishUISlotsSnapshot()
        notify_post(PluginPaths.changedNotification)

        if let created {
            return created.summary()
        }
        return PluginSummary(
            manifest: record.manifest,
            enabled: false,
            state: .disabled,
            hasUI: record.manifest.ui != nil
        )
    }

    func setEnabled(_ enabled: Bool, pluginID: String) throws -> PluginSummary {
        try store.setEnabled(enabled, for: pluginID)
        return try reload(pluginID: pluginID)
    }

    func updateConfig(_ config: [String: JSONValue], pluginID: String) throws {
        try store.updateConfig(config, for: pluginID)
        lock.lock()
        let ctx = contexts[pluginID]
        lock.unlock()
        ctx?.updateConfig(config)
    }

    func shutdown() {
        lock.lock()
        let active = Array(contexts.values)
        contexts.removeAll()
        started = false
        lock.unlock()
        for ctx in active { ctx.deactivate() }
        publishPetBridgeSnapshot()
        publishUISlotsSnapshot()
    }

    func uiSlotsSnapshot() -> PluginUISlotsSnapshot {
        lock.lock()
        let active = contexts.values.sorted { $0.pluginID < $1.pluginID }
        let present = latestPresent
        lock.unlock()

        return PluginUISlotsSnapshot(
            updatedAt: Date().timeIntervalSince1970,
            composerItems: active.flatMap { $0.registeredComposerSlots() }.sorted { ($0.order, $0.pluginID, $0.itemID) < ($1.order, $1.pluginID, $1.itemID) },
            banners: active.flatMap { $0.registeredBanners() }.sorted { ($0.order, $0.pluginID, $0.bannerID) < ($1.order, $1.pluginID, $1.bannerID) },
            menuMutations: active.flatMap { $0.registeredMenuMutations() }.sorted { ($0.order, $0.pluginID, $0.mutationID) < ($1.order, $1.pluginID, $1.mutationID) },
            settingsMutations: active.flatMap { $0.registeredSettingsMutations() }.sorted { ($0.order, $0.pluginID, $0.mutationID) < ($1.order, $1.pluginID, $1.mutationID) },
            sidebarItems: active.flatMap { $0.registeredSidebarItems() }.sorted { ($0.order, $0.pluginID, $0.itemID) < ($1.order, $1.pluginID, $1.itemID) },
            commands: active.flatMap { $0.registeredSlashCommands() }.sorted { $0.name < $1.name },
            navbarItems: active.flatMap { $0.registeredNavBarItems() }.sorted { ($0.order, $0.pluginID, $0.itemID) < ($1.order, $1.pluginID, $1.itemID) },
            overlays: active.flatMap { $0.registeredOverlays() }.sorted { ($0.order, $0.pluginID, $0.overlayID) < ($1.order, $1.pluginID, $1.overlayID) },
            viewPatches: active.flatMap { $0.registeredViewPatches() }.sorted { ($0.order, $0.pluginID, $0.patchID) < ($1.order, $1.pluginID, $1.patchID) },
            themeOverrides: active.compactMap { $0.registeredThemeOverride() }.sorted { ($0.order, $0.pluginID) < ($1.order, $1.pluginID) },
            latestPresent: present
        )
    }

    func invokeUISlot(pluginID: String, surface: String, targetID: String, payload: JSONValue) async throws -> PluginUIActionResponse {
        lock.lock()
        let target: PluginJSContext?
        if !pluginID.isEmpty {
            target = contexts[pluginID]
        } else if surface == "command" {
            target = contexts.values.sorted { $0.pluginID < $1.pluginID }.first { $0.hasSlashCommand(named: targetID) }
        } else {
            target = nil
        }
        lock.unlock()
        guard let target else {
            throw LurosError(.unavailable, "Plugin \(pluginID) is not running")
        }
        let response = try await target.invokeSlotAction(surface: surface, targetID: targetID, payload: payload)
        if let bubble = response.bubble, !bubble.isEmpty {
            recordPetBubble(PluginPetBubble(pluginID: target.pluginID, text: bubble))
        }
        return response
    }

    func listSummaries() -> [PluginSummary] {
        let installed = store.installedPlugins()
        lock.lock()
        let snapshot = contexts
        lock.unlock()

        return installed.map { record in
            if let ctx = snapshot[record.manifest.id] {
                return ctx.summary()
            }
            return PluginSummary(
                manifest: record.manifest,
                enabled: record.enabled,
                state: record.enabled ? .stopped : .disabled,
                hasUI: record.manifest.ui != nil
            )
        }
    }

    func listTools() -> [PluginToolDescriptor] {
        lock.lock()
        let active = contexts.values.sorted { $0.pluginID < $1.pluginID }
        lock.unlock()
        return active.flatMap { $0.registeredTools() }
    }

    func listPetActions() -> [PluginPetAction] {
        lock.lock()
        let active = contexts.values.sorted { $0.pluginID < $1.pluginID }
        lock.unlock()
        return active.flatMap { $0.registeredPetActions() }
    }

    func callTool(name: String, arguments: JSONValue, meta: JSONValue) async throws -> PluginToolCallOutcome {
        lock.lock()
        let target = contexts.values.sorted { $0.pluginID < $1.pluginID }.first { $0.hasTool(named: name) }
        lock.unlock()
        guard let target else {
            throw LurosError(.notFound, "No enabled plugin provides tool \(name)")
        }
        return try await target.callTool(name: name, arguments: arguments, meta: meta)
    }

    func runHook(event: PluginHookEvent, payload: JSONValue) async -> PluginHookOutcome {
        lock.lock()
        let active = contexts.values.sorted { $0.pluginID < $1.pluginID }
        lock.unlock()

        var combined = PluginHookOutcome()
        var currentPayload = payload

        for ctx in active {
            let outcome = await ctx.runHook(event: event, payload: currentPayload)
            if outcome.blocked {
                return outcome
            }
            if let args = outcome.modifiedArguments {
                combined.modifiedArguments = args
                if case var .object(dict) = currentPayload {
                    dict["arguments"] = args
                    currentPayload = .object(dict)
                }
            }
            if let out = outcome.modifiedOutput {
                combined.modifiedOutput = out
                if case var .object(dict) = currentPayload {
                    dict["output"] = .string(out)
                    currentPayload = .object(dict)
                }
            }
            if !outcome.promptSections.isEmpty {
                combined.promptSections.append(contentsOf: outcome.promptSections)
            }
            if let card = outcome.card {
                combined.card = card
            }
        }
        return combined
    }

    func invokeUIMessage(pluginID: String, method: String, payload: JSONValue) async throws -> JSONValue {
        lock.lock()
        let ctx = contexts[pluginID]
        lock.unlock()
        guard let ctx else {
            throw LurosError(.unavailable, "Plugin \(pluginID) is not running")
        }
        return try await ctx.invokeUIMessage(method: method, payload: payload)
    }

    func invokePetAction(pluginID: String, actionID: String) async throws -> String? {
        lock.lock()
        let ctx = contexts[pluginID]
        lock.unlock()
        guard let ctx else {
            throw LurosError(.unavailable, "Plugin \(pluginID) is not running")
        }
        let text = try await ctx.invokePetAction(actionID: actionID)
        if let text, !text.isEmpty {
            recordPetBubble(PluginPetBubble(pluginID: pluginID, text: text))
        }
        return text
    }

    func recentLogs(pluginID: String? = nil, limit: Int = 100) -> [PluginLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        let filtered = pluginID.map { id in logs.filter { $0.pluginID == id } } ?? logs
        return Array(filtered.suffix(max(1, min(limit, maxLogEntries))))
    }

    @discardableResult
    func addUIEventObserver(_ observer: @escaping @Sendable (String, String, JSONValue) -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        uiEventObservers[token] = observer
        lock.unlock()
        return token
    }

    func removeUIEventObserver(_ token: UUID) {
        lock.lock()
        uiEventObservers.removeValue(forKey: token)
        lock.unlock()
    }

    // MARK: - Internal Helpers

    private func makeContext(for record: InstalledPluginRecord) -> PluginJSContext {
        PluginJSContext(
            record: record,
            onLog: { [weak self] entry in
                self?.appendLog(entry)
            },
            onPetBubble: { [weak self] bubble in
                self?.recordPetBubble(bubble)
            },
            onUIEvent: { [weak self] pluginID, panelID, payload in
                self?.dispatchUIEvent(pluginID: pluginID, panelID: panelID, payload: payload)
            },
            onUISlotsChanged: { [weak self] in
                self?.publishUISlotsSnapshot()
            },
            onUIPresent: { [weak self] directive in
                self?.recordUIPresent(directive)
            },
            onTriggerAgent: { [weak self] projectID, prompt in
                self?.triggerAgent(projectID: projectID, prompt: prompt)
            },
            onNotify: { [weak self] title, body in
                self?.postNotification(pluginID: record.manifest.id, title: title, body: body)
            },
            onNativeExec: { [weak self] pluginID, op, params in
                guard let self else { throw LurosError(.unavailable, "Plugin engine stopped") }
                if let bridge = self.nativeBridge {
                    return try await bridge.call(
                        method: PluginNativeRPC.exec,
                        params: .object(["pluginID": .string(pluginID), "op": .string(op), "params": params])
                    )
                }
                return try await PluginNativeExecutor.shared.execute(pluginID: pluginID, op: op, params: params)
            },
            onNativeGrant: { [weak self] pluginID in
                guard let self else { return false }
                if let bridge = self.nativeBridge {
                    let result = try await bridge.call(
                        method: PluginNativeRPC.requestGrant,
                        params: .object(["pluginID": .string(pluginID)])
                    )
                    return result.objectValue?["granted"]?.boolValue ?? false
                }
                return await PluginNativeGrantPrompt.request(pluginID: pluginID)
            }
        )
    }

    func notifyNativeEvent(pluginID: String, subID: String, payload: JSONValue) {
        lock.lock()
        let ctx = contexts[pluginID]
        lock.unlock()
        ctx?.notifyNativeEvent(subID: subID, payload: payload)
    }

    private func appendLog(_ entry: PluginLogEntry) {
        lock.lock()
        logs.append(entry)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
        lock.unlock()
    }

    private func recordPetBubble(_ bubble: PluginPetBubble) {
        lock.lock()
        latestBubble = bubble
        lock.unlock()
        publishPetBridgeSnapshot()
    }

    private func recordUIPresent(_ directive: PluginUIPresentDirective) {
        lock.lock()
        latestPresent = directive
        lock.unlock()
        publishUISlotsSnapshot()
    }

    private func publishUISlotsSnapshot() {
        let snapshot = uiSlotsSnapshot()
        try? store.ensureDirectory()
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: uiSlotsURL, options: .atomic)
            notify_post(PluginPaths.uiSlotsNotification)
        }
    }

    private func dispatchUIEvent(pluginID: String, panelID: String, payload: JSONValue) {
        lock.lock()
        let observers = Array(uiEventObservers.values)
        lock.unlock()
        for observer in observers {
            observer(pluginID, panelID, payload)
        }
    }

    private func publishPetBridgeSnapshot() {
        let actions = listPetActions()
        lock.lock()
        let bubble = latestBubble
        lock.unlock()
        let snapshot = PluginPetBridgeSnapshot(
            updatedAt: Date().timeIntervalSince1970,
            actions: actions,
            latestBubble: bubble
        )
        try? store.ensureDirectory()
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: petBridgeURL, options: .atomic)
            notify_post(PluginPaths.petActionsNotification)
        }
    }

    private func triggerAgent(projectID: String?, prompt: String) {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task.detached {
            do {
                let targetProject = projectID ?? "__general__"
                let opened = try await LurosService.app.agentOpen(
                    AgentOpenRequest(projectID: targetProject)
                )
                try await LurosService.app.agentPrompt(
                    sessionID: opened.sessionID,
                    text: trimmed
                )
            } catch {
                NSLog("Luros plugin triggerAgent failed: %@", String(describing: error))
            }
        }
    }

    private func postNotification(pluginID: String, title: String, body: String) {
        let text = title.isEmpty ? body : "\(title): \(body)"
        recordPetBubble(PluginPetBubble(pluginID: pluginID, text: text, duration: 5.0))
    }
}

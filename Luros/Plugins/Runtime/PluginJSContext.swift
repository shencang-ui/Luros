import Darwin
import Dispatch
import Foundation
import JavaScriptCore
import LurosCore
import LurosProtocol
import Network

/// Isolated `JavaScriptCore` runtime container for a single enabled plugin.
///
/// Every resource created by the plugin (timers, HTTP listeners, registered tools,
/// hooks, UI handlers, pet actions) is tracked and torn down on `deactivate()`,
/// guaranteeing zero leaks on hot-reload or disable.
final class PluginJSContext: @unchecked Sendable {
    struct RegisteredTool {
        var descriptor: PluginToolDescriptor
        var handler: JSValue
    }

    struct RegisteredPanel: Sendable, Hashable {
        var id: String
        var title: String
        var icon: String?
        var entry: String
        var placement: [String]
    }

    let record: InstalledPluginRecord
    let pluginID: String
    let pluginName: String
    let queue: DispatchQueue

    private let vm: JSVirtualMachine
    private var context: JSContext?
    private var disposed = false
    private var isActivating = false

    private var tools: [String: RegisteredTool] = [:]
    private var hooks: [PluginHookEvent: [JSValue]] = [:]
    private var uiMessageHandlers: [JSValue] = []
    private var panels: [RegisteredPanel] = []
    private var petActions: [String: (action: PluginPetAction, handler: JSValue)] = [:]
    private var composerSlots: [String: (item: PluginComposerSlotItem, handler: JSValue?)] = [:]
    private var bannerSlots: [String: (item: PluginBannerItem, handler: JSValue?)] = [:]
    private var menuSlots: [String: (mutation: PluginMenuSlotMutation, handler: JSValue?)] = [:]
    private var settingsSlots: [String: (mutation: PluginSettingsSlotMutation, onTap: JSValue?, onToggle: JSValue?)] = [:]
    private var sidebarSlots: [String: (item: PluginSidebarItem, handler: JSValue?)] = [:]
    private var slashCommands: [String: (item: PluginSlashCommandItem, handler: JSValue)] = [:]
    private var navbarSlots: [String: (item: PluginNavBarItem, handler: JSValue?)] = [:]
    private var overlaySlots: [String: (item: PluginOverlayItem, handler: JSValue?)] = [:]
    private var viewPatchSlots: [String: (patch: PluginViewPatch, onTap: JSValue?, onToggle: JSValue?)] = [:]
    private var themeOverrideSlot: PluginThemeOverride?
    private var screenChangeHandlers: [JSValue] = []
    private var configChangeHandlers: [JSValue] = []

    private var timers: [Int: DispatchSourceTimer] = [:]
    private var nextTimerID = 1
    private var httpListeners: [NWListener] = []
    private var pendingCallbacks: [String: (Result<JSONValue, Error>) -> Void] = [:]

    private let storageURL: URL
    private let logURL: URL
    private var storageCache: [String: JSONValue] = [:]
    private var configCache: [String: JSONValue]

    private let onLog: @Sendable (PluginLogEntry) -> Void
    private let onPetBubble: @Sendable (PluginPetBubble) -> Void
    private let onUIEvent: @Sendable (String, String, JSONValue) -> Void
    private let onUISlotsChanged: @Sendable () -> Void
    private let onUIPresent: @Sendable (PluginUIPresentDirective) -> Void
    private let onTriggerAgent: @Sendable (String?, String) -> Void
    private let onNotify: @Sendable (String, String) -> Void
    private let onNativeExec: @Sendable (String, String, JSONValue) async throws -> JSONValue
    private let onNativeGrant: @Sendable (String) async throws -> Bool
    private var nativeEventHandlers: [String: JSValue] = [:]

    private(set) var state: PluginRuntimeState = .stopped
    private(set) var lastError: String?

    init(
        record: InstalledPluginRecord,
        onLog: @escaping @Sendable (PluginLogEntry) -> Void,
        onPetBubble: @escaping @Sendable (PluginPetBubble) -> Void,
        onUIEvent: @escaping @Sendable (String, String, JSONValue) -> Void,
        onUISlotsChanged: @escaping @Sendable () -> Void,
        onUIPresent: @escaping @Sendable (PluginUIPresentDirective) -> Void,
        onTriggerAgent: @escaping @Sendable (String?, String) -> Void,
        onNotify: @escaping @Sendable (String, String) -> Void,
        onNativeExec: @escaping @Sendable (String, String, JSONValue) async throws -> JSONValue,
        onNativeGrant: @escaping @Sendable (String) async throws -> Bool
    ) {
        self.record = record
        self.pluginID = record.manifest.id
        self.pluginName = record.manifest.localizedName()
        self.queue = DispatchQueue(label: "com.fluoxetine.luros.plugin.\(record.manifest.id)")
        self.vm = JSVirtualMachine()
        self.storageURL = record.directory.appendingPathComponent(".storage.json")
        self.logURL = record.directory.appendingPathComponent(".plugin.log")
        self.configCache = record.config
        self.onLog = onLog
        self.onPetBubble = onPetBubble
        self.onUIEvent = onUIEvent
        self.onUISlotsChanged = onUISlotsChanged
        self.onUIPresent = onUIPresent
        self.onTriggerAgent = onTriggerAgent
        self.onNotify = onNotify
        self.onNativeExec = onNativeExec
        self.onNativeGrant = onNativeGrant
    }

    /// Executor callback (gesture / KVO / notification / displayLink / hook)
    /// routed back to the JS subscription handler on the plugin queue.
    func notifyNativeEvent(subID: String, payload: JSONValue) {
        queue.async { [weak self] in
            guard let self, !self.disposed else { return }
            guard let handler = self.nativeEventHandlers[subID] else { return }
            handler.call(withArguments: [Self.jsonValueToJSObject(payload)])
        }
    }

    func activate() {
        queue.sync {
            guard !disposed else { return }
            loadStorageOnQueue()

            let ctx = JSContext(virtualMachine: vm)!
            ctx.name = "LurosPlugin:\(pluginID)"
            ctx.exceptionHandler = { [weak self] _, exception in
                guard let self else { return }
                let msg = exception?.toString() ?? "Unknown JS exception"
                self.recordErrorOnQueue(msg)
            }
            self.context = ctx

            installHostBindings(on: ctx)

            if let ui = record.manifest.ui {
                panels.append(RegisteredPanel(
                    id: "main",
                    title: PluginManifest.resolveLocalized(ui.localizedTitles, fallback: ui.title ?? pluginName),
                    icon: record.manifest.icon,
                    entry: ui.entry,
                    placement: ui.placement ?? ["plugins"]
                ))
            }

            let mainRel = record.manifest.main ?? "backend.js"
            let mainURL = record.directory.appendingPathComponent(mainRel)
            if FileManager.default.fileExists(atPath: mainURL.path) {
                guard let rootReal = Self.realpathString(record.directory.path),
                      let mainReal = Self.realpathString(mainURL.path),
                      mainReal.hasPrefix(rootReal + "/"),
                      let source = try? String(contentsOfFile: mainReal, encoding: .utf8)
                else {
                    recordErrorOnQueue("Unable to read plugin entry script: \(mainRel)")
                    return
                }

                // Wrap in CommonJS-compatible loader and invoke activate(ctx).
                let bootstrap = """
                (function() {
                    var module = { exports: {} };
                    var exports = module.exports;
                    \(source)
                    var exported = module.exports || exports;
                    globalThis.__lurosPluginExports = exported;
                    if (typeof exported === 'function') {
                        exported(globalThis.__lurosCtx);
                    } else if (exported && typeof exported.activate === 'function') {
                        exported.activate(globalThis.__lurosCtx);
                    }
                })();
                """
                isActivating = true
                defer { isActivating = false }
                ctx.evaluateScript(bootstrap, withSourceURL: URL(fileURLWithPath: mainReal))
            }

            if lastError == nil {
                state = .running
                appendLogOnQueue(level: "info", message: "Activated \(pluginID) v\(record.manifest.version)")
            }
        }
    }

    func deactivate() {
        queue.sync {
            guard !disposed else { return }
            disposed = true

            if let ctx = context {
                ctx.evaluateScript("""
                try {
                    if (globalThis.__lurosPluginExports && typeof globalThis.__lurosPluginExports.deactivate === 'function') {
                        globalThis.__lurosPluginExports.deactivate();
                    }
                } catch (e) {}
                """)
            }

            for (_, timer) in timers {
                timer.cancel()
            }
            timers.removeAll()

            for listener in httpListeners {
                listener.cancel()
            }
            httpListeners.removeAll()

            for (_, completion) in pendingCallbacks {
                completion(.failure(LurosError(.unavailable, "plugin deactivated")))
            }
            pendingCallbacks.removeAll()

            tools.removeAll()
            hooks.removeAll()
            uiMessageHandlers.removeAll()
            petActions.removeAll()
            composerSlots.removeAll()
            bannerSlots.removeAll()
            menuSlots.removeAll()
            settingsSlots.removeAll()
            sidebarSlots.removeAll()
            slashCommands.removeAll()
            navbarSlots.removeAll()
            overlaySlots.removeAll()
            viewPatchSlots.removeAll()
            themeOverrideSlot = nil
            screenChangeHandlers.removeAll()
            configChangeHandlers.removeAll()
            context = nil
            state = .stopped
        }
    }

    func updateConfig(_ config: [String: JSONValue]) {
        queue.async { [self] in
            guard !disposed, let ctx = context else { return }
            configCache = config
            let jsConfig = Self.jsonValueToJSObject(.object(config))
            for handler in configChangeHandlers {
                handler.call(withArguments: [jsConfig])
            }
            _ = ctx
        }
    }

    func summary() -> PluginSummary {
        queue.sync {
            PluginSummary(
                manifest: record.manifest,
                enabled: record.enabled,
                state: state,
                lastError: lastError,
                toolNames: tools.keys.sorted(),
                hookNames: hooks.keys.map(\.rawValue).sorted(),
                petActionCount: petActions.count,
                hasUI: record.manifest.ui != nil || !panels.isEmpty
            )
        }
    }

    func registeredTools() -> [PluginToolDescriptor] {
        queue.sync {
            tools.values.map(\.descriptor).sorted { $0.name < $1.name }
        }
    }

    func registeredPanels() -> [RegisteredPanel] {
        queue.sync { panels }
    }

    func registeredPetActions() -> [PluginPetAction] {
        queue.sync {
            petActions.values.map(\.action).sorted { $0.actionID < $1.actionID }
        }
    }

    func registeredComposerSlots() -> [PluginComposerSlotItem] {
        queue.sync {
            composerSlots.values.map(\.item).sorted { ($0.order, $0.itemID) < ($1.order, $1.itemID) }
        }
    }

    func registeredBanners() -> [PluginBannerItem] {
        queue.sync {
            bannerSlots.values.map(\.item).sorted { ($0.order, $0.bannerID) < ($1.order, $1.bannerID) }
        }
    }

    func registeredMenuMutations() -> [PluginMenuSlotMutation] {
        queue.sync {
            menuSlots.values.map(\.mutation).sorted { ($0.order, $0.mutationID) < ($1.order, $1.mutationID) }
        }
    }

    func registeredSettingsMutations() -> [PluginSettingsSlotMutation] {
        queue.sync {
            settingsSlots.values.map(\.mutation).sorted { ($0.order, $0.mutationID) < ($1.order, $1.mutationID) }
        }
    }

    func registeredSidebarItems() -> [PluginSidebarItem] {
        queue.sync {
            sidebarSlots.values.map(\.item).sorted { ($0.order, $0.itemID) < ($1.order, $1.itemID) }
        }
    }

    func registeredSlashCommands() -> [PluginSlashCommandItem] {
        queue.sync {
            slashCommands.values.map(\.item).sorted { $0.name < $1.name }
        }
    }

    func registeredNavBarItems() -> [PluginNavBarItem] {
        queue.sync {
            navbarSlots.values.map(\.item).sorted { ($0.order, $0.itemID) < ($1.order, $1.itemID) }
        }
    }

    func registeredOverlays() -> [PluginOverlayItem] {
        queue.sync {
            overlaySlots.values.map(\.item).sorted { ($0.order, $0.overlayID) < ($1.order, $1.overlayID) }
        }
    }

    func registeredViewPatches() -> [PluginViewPatch] {
        queue.sync {
            viewPatchSlots.values.map(\.patch).sorted { ($0.order, $0.patchID) < ($1.order, $1.patchID) }
        }
    }

    func registeredThemeOverride() -> PluginThemeOverride? {
        queue.sync { themeOverrideSlot }
    }

    func notifyScreenChanged(_ snapshot: PluginScreenTreeSnapshot) {
        queue.async { [self] in
            guard !disposed, !screenChangeHandlers.isEmpty else { return }
            let payload: JSONValue = .object([
                "topScreen": .string(snapshot.topScreen),
                "title": snapshot.title.map(JSONValue.string) ?? .null,
                "visibleScreens": .array(snapshot.visibleScreens.map(JSONValue.string)),
                "updatedAt": .number(snapshot.updatedAt),
            ])
            let jsArg = Self.jsonValueToJSObject(payload)
            for handler in screenChangeHandlers {
                handler.call(withArguments: [jsArg])
            }
        }
    }

    func hasSlashCommand(named name: String) -> Bool {
        queue.sync { slashCommands[name.lowercased()] != nil }
    }

    func invokeSlotAction(
        surface: String,
        targetID: String,
        payload: JSONValue,
        timeoutSeconds: Double = 15.0
    ) async throws -> PluginUIActionResponse {
        let raw = try await invokeAsyncJS(timeoutSeconds: timeoutSeconds) { [self] ctx, callbackID in
            let handler: JSValue?
            switch surface {
            case "composer":
                handler = composerSlots[targetID]?.handler
            case "banner":
                handler = bannerSlots[targetID]?.handler
            case "menu":
                handler = menuSlots[targetID]?.handler
            case "settings":
                handler = settingsSlots[targetID]?.onTap
            case "settingsToggle":
                if var entry = settingsSlots[targetID], let value = payload["value"]?.boolValue {
                    entry.mutation.toggleValue = value
                    settingsSlots[targetID] = entry
                    self.notifyUISlotsChangedAsync()
                }
                handler = settingsSlots[targetID]?.onToggle
            case "sidebar":
                handler = sidebarSlots[targetID]?.handler
            case "command":
                handler = slashCommands[targetID.lowercased()]?.handler
            case "navbar":
                handler = navbarSlots[targetID]?.handler
            case "overlay":
                handler = overlaySlots[targetID]?.handler
            case "patch":
                handler = viewPatchSlots[targetID]?.onTap
            case "patchToggle":
                if var entry = viewPatchSlots[targetID], let value = payload["value"]?.boolValue {
                    entry.patch.toggleValue = value
                    viewPatchSlots[targetID] = entry
                    self.notifyUISlotsChangedAsync()
                }
                handler = viewPatchSlots[targetID]?.onToggle
            default:
                handler = nil
            }
            guard let handler, !handler.isUndefined, !handler.isNull else {
                completePendingOnQueue(callbackID, result: .success(.null))
                return
            }
            let argObj = Self.jsonValueToJSObject(payload)
            ctx.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [handler, [argObj], callbackID])
        }
        return parseUIActionResponse(raw)
    }

    private func notifyUISlotsChangedAsync() {
        guard !isActivating else { return }
        let cb = onUISlotsChanged
        DispatchQueue.global(qos: .userInitiated).async { cb() }
    }

    private func parseUIActionResponse(_ value: JSONValue) -> PluginUIActionResponse {
        switch value {
        case let .string(str):
            return str.isEmpty ? PluginUIActionResponse() : PluginUIActionResponse(message: str)
        case let .object(dict):
            return PluginUIActionResponse(
                title: dict["title"]?.stringValue,
                message: dict["message"]?.stringValue ?? dict["text"]?.stringValue,
                openPanel: dict["openPanel"]?.boolValue,
                sendPrompt: dict["sendPrompt"]?.stringValue,
                bubble: dict["bubble"]?.stringValue
            )
        default:
            return PluginUIActionResponse()
        }
    }

    func hasTool(named name: String) -> Bool {
        queue.sync { tools[name] != nil }
    }

    func callTool(name: String, arguments: JSONValue, meta: JSONValue, timeoutSeconds: Double = 30.0) async throws -> PluginToolCallOutcome {
        let raw = try await invokeAsyncJS(timeoutSeconds: timeoutSeconds) { [self] ctx, callbackID in
            guard let entry = tools[name] else {
                completePendingOnQueue(callbackID, result: .failure(LurosError(.notFound, "Unknown plugin tool: \(name)")))
                return
            }
            let argObj = Self.jsonValueToJSObject(arguments)
            let metaObj = Self.jsonValueToJSObject(meta)
            ctx.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [entry.handler, [argObj, metaObj], callbackID])
        }
        return parseToolOutcome(raw)
    }

    func runHook(event: PluginHookEvent, payload: JSONValue, timeoutSeconds: Double = 10.0) async -> PluginHookOutcome {
        let handlerCount = queue.sync { hooks[event]?.count ?? 0 }
        guard handlerCount > 0 else { return PluginHookOutcome() }

        var aggregate = PluginHookOutcome()
        var currentPayload = payload

        for idx in 0 ..< handlerCount {
            do {
                let value = try await invokeAsyncJS(timeoutSeconds: timeoutSeconds) { [self] ctx, callbackID in
                    guard let list = hooks[event], idx < list.count else {
                        completePendingOnQueue(callbackID, result: .success(.null))
                        return
                    }
                    let argObj = Self.jsonValueToJSObject(currentPayload)
                    ctx.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [list[idx], [argObj], callbackID])
                }
                if case let .object(dict) = value {
                    if dict["block"]?.boolValue == true {
                        aggregate.blocked = true
                        aggregate.reason = dict["reason"]?.stringValue ?? "Blocked by plugin \(pluginName)"
                        return aggregate
                    }
                    if let modifiedArgs = dict["arguments"] {
                        aggregate.modifiedArguments = modifiedArgs
                        if case var .object(pDict) = currentPayload {
                            pDict["arguments"] = modifiedArgs
                            currentPayload = .object(pDict)
                        }
                    }
                    if let modifiedOut = dict["output"]?.stringValue {
                        aggregate.modifiedOutput = modifiedOut
                        if case var .object(pDict) = currentPayload {
                            pDict["output"] = .string(modifiedOut)
                            currentPayload = .object(pDict)
                        }
                    }
                    if let prompt = dict["prompt"]?.stringValue, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        aggregate.promptSections.append(prompt)
                    }
                    if let prompts = dict["prompts"]?.arrayValue {
                        for item in prompts {
                            if let s = item.stringValue, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                aggregate.promptSections.append(s)
                            }
                        }
                    }
                    if let cardValue = dict["card"], let card = parseCard(cardValue) {
                        aggregate.card = card
                    }
                } else if case let .string(str) = value, event == .beforePrompt, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    aggregate.promptSections.append(str)
                }
            } catch {
                queue.async { [self] in
                    appendLogOnQueue(level: "warn", message: "Hook \(event.rawValue) failed: \(error.localizedDescription)")
                }
            }
        }
        return aggregate
    }

    func invokeUIMessage(method: String, payload: JSONValue, timeoutSeconds: Double = 20.0) async throws -> JSONValue {
        try await invokeAsyncJS(timeoutSeconds: timeoutSeconds) { [self] ctx, callbackID in
            guard let handler = uiMessageHandlers.last else {
                completePendingOnQueue(callbackID, result: .failure(LurosError(.notFound, "Plugin \(pluginID) registered no UI message handler")))
                return
            }
            let payloadObj = Self.jsonValueToJSObject(payload)
            ctx.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [handler, [method, payloadObj], callbackID])
        }
    }

    func invokePetAction(actionID: String, timeoutSeconds: Double = 15.0) async throws -> String? {
        let value = try await invokeAsyncJS(timeoutSeconds: timeoutSeconds) { [self] ctx, callbackID in
            guard let item = petActions[actionID] else {
                completePendingOnQueue(callbackID, result: .failure(LurosError(.notFound, "Unknown pet action: \(actionID)")))
                return
            }
            ctx.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [item.handler, [], callbackID])
        }
        if let str = value.stringValue, !str.isEmpty {
            return str
        }
        if let dict = value.objectValue, let text = dict["bubble"]?.stringValue ?? dict["text"]?.stringValue, !text.isEmpty {
            return text
        }
        return nil
    }

    // MARK: - Async JS Bridge

    private func invokeAsyncJS(
        timeoutSeconds: Double,
        start: @escaping (JSContext, String) -> Void
    ) async throws -> JSONValue {
        let callbackID = UUID().uuidString.lowercased()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard !disposed, let ctx = context else {
                    continuation.resume(throwing: LurosError(.unavailable, "Plugin \(pluginID) is not running"))
                    return
                }
                pendingCallbacks[callbackID] = { result in
                    continuation.resume(with: result)
                }
                queue.asyncAfter(deadline: .now() + timeoutSeconds) { [weak self] in
                    self?.completePendingOnQueue(
                        callbackID,
                        result: .failure(LurosError(.unavailable, "Plugin \(self?.pluginID ?? "") timed out after \(Int(timeoutSeconds))s"))
                    )
                }
                start(ctx, callbackID)
            }
        }
    }

    private func completePendingOnQueue(_ callbackID: String, result: Result<JSONValue, Error>) {
        guard let completion = pendingCallbacks.removeValue(forKey: callbackID) else { return }
        completion(result)
    }

    // MARK: - Host Bindings

    private func installHostBindings(on ctx: JSContext) {
        // Resolve/Reject callbacks for native -> JS async invocation and JS -> native async APIs.
        let resolveBlock: @convention(block) (String, JSValue) -> Void = { [weak self] id, value in
            guard let self else { return }
            let json = Self.jsValueToJSONValue(value)
            self.completePendingOnQueue(id, result: .success(json))
        }
        let rejectBlock: @convention(block) (String, String) -> Void = { [weak self] id, message in
            guard let self else { return }
            self.completePendingOnQueue(id, result: .failure(LurosError(.internal, message)))
        }
        ctx.setObject(resolveBlock, forKeyedSubscript: "__lurosNativeResolve" as NSString)
        ctx.setObject(rejectBlock, forKeyedSubscript: "__lurosNativeReject" as NSString)

        // Native capability reverse channel (ctx.native.*). Ops round-trip to
        // the app executor (socket in standalone host, direct in-process).
        let nativeExecBlock: @convention(block) (String, JSValue, JSValue, JSValue) -> Void = { [weak self] op, paramsVal, resolve, reject in
            guard let self else { return }
            let params = Self.jsValueToJSONValue(paramsVal)
            let exec = self.onNativeExec
            let pluginID = self.pluginID
            Task {
                do {
                    let result = try await exec(pluginID, op, params)
                    self.queue.async {
                        guard !self.disposed else { return }
                        resolve.call(withArguments: [Self.jsonValueToJSObject(result)])
                    }
                } catch {
                    self.queue.async {
                        guard !self.disposed else { return }
                        reject.call(withArguments: [error.localizedDescription])
                    }
                }
            }
        }
        ctx.setObject(nativeExecBlock, forKeyedSubscript: "__lurosNativeExec" as NSString)
        let nativeGrantBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] resolve, reject in
            guard let self else { return }
            let grant = self.onNativeGrant
            let pluginID = self.pluginID
            Task {
                do {
                    let granted = try await grant(pluginID)
                    self.queue.async {
                        guard !self.disposed else { return }
                        resolve.call(withArguments: [granted])
                    }
                } catch {
                    self.queue.async {
                        guard !self.disposed else { return }
                        reject.call(withArguments: [error.localizedDescription])
                    }
                }
            }
        }
        ctx.setObject(nativeGrantBlock, forKeyedSubscript: "__lurosNativeGrant" as NSString)
        let nativeOnBlock: @convention(block) (String, JSValue) -> Void = { [weak self] subID, handler in
            self?.nativeEventHandlers[subID] = handler
        }
        ctx.setObject(nativeOnBlock, forKeyedSubscript: "__lurosNativeOn" as NSString)
        let nativeOffBlock: @convention(block) (String) -> Void = { [weak self] subID in
            self?.nativeEventHandlers[subID] = nil
        }
        ctx.setObject(nativeOffBlock, forKeyedSubscript: "__lurosNativeOff" as NSString)

        // Logging
        let logBlock: @convention(block) (String, String) -> Void = { [weak self] level, message in
            self?.appendLogOnQueue(level: level, message: message)
        }
        ctx.setObject(logBlock, forKeyedSubscript: "__lurosLog" as NSString)

        // Timers
        let setTimerBlock: @convention(block) (JSValue, Double, Bool) -> Int = { [weak self] fn, ms, repeats in
            guard let self, !self.disposed else { return 0 }
            let id = self.nextTimerID
            self.nextTimerID += 1
            let delay = max(10.0, ms) / 1000.0
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            if repeats {
                timer.schedule(deadline: .now() + delay, repeating: delay)
            } else {
                timer.schedule(deadline: .now() + delay)
            }
            timer.setEventHandler { [weak self] in
                guard let self, !self.disposed else { return }
                fn.call(withArguments: [])
                if !repeats {
                    self.timers.removeValue(forKey: id)?.cancel()
                }
            }
            self.timers[id] = timer
            timer.resume()
            return id
        }
        let clearTimerBlock: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        ctx.setObject(setTimerBlock, forKeyedSubscript: "__lurosSetTimer" as NSString)
        ctx.setObject(clearTimerBlock, forKeyedSubscript: "__lurosClearTimer" as NSString)

        // Tools registration
        let registerToolBlock: @convention(block) (String, String, JSValue, JSValue) -> Void = { [weak self] name, desc, schemaVal, handler in
            guard let self, !self.disposed else { return }
            let params = Self.jsValueToJSONValue(schemaVal)
            let descriptor = PluginToolDescriptor(
                pluginID: self.pluginID,
                pluginName: self.pluginName,
                name: name,
                description: desc,
                parameters: params == .null ? .object(["type": .string("object"), "properties": .object([:])]) : params
            )
            self.tools[name] = RegisteredTool(descriptor: descriptor, handler: handler)
        }
        ctx.setObject(registerToolBlock, forKeyedSubscript: "__lurosRegisterTool" as NSString)

        // Hooks registration
        let registerHookBlock: @convention(block) (String, JSValue) -> Void = { [weak self] eventName, handler in
            guard let self, !self.disposed, let event = PluginHookEvent(rawValue: eventName) else { return }
            self.hooks[event, default: []].append(handler)
        }
        ctx.setObject(registerHookBlock, forKeyedSubscript: "__lurosRegisterHook" as NSString)

        // UI registration & messaging
        let registerPanelBlock: @convention(block) (JSValue) -> Void = { [weak self] specVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue,
                  let entry = dict["entry"]?.stringValue
            else { return }
            let title = dict["title"]?.stringValue ?? self.pluginName
            let icon = dict["icon"]?.stringValue ?? self.record.manifest.icon
            let placement = dict["placement"]?.arrayValue?.compactMap(\.stringValue) ?? ["plugins"]
            self.panels.removeAll { $0.id == id }
            self.panels.append(RegisteredPanel(id: id, title: title, icon: icon, entry: entry, placement: placement))
        }
        let onUIMessageBlock: @convention(block) (JSValue) -> Void = { [weak self] handler in
            guard let self, !self.disposed else { return }
            self.uiMessageHandlers.append(handler)
        }
        let postUIMessageBlock: @convention(block) (String, JSValue) -> Void = { [weak self] panelID, payloadVal in
            guard let self, !self.disposed else { return }
            let payload = Self.jsValueToJSONValue(payloadVal)
            let callback = self.onUIEvent
            let pid = self.pluginID
            DispatchQueue.global(qos: .userInitiated).async {
                callback(pid, panelID, payload)
            }
        }
        ctx.setObject(registerPanelBlock, forKeyedSubscript: "__lurosRegisterPanel" as NSString)
        ctx.setObject(onUIMessageBlock, forKeyedSubscript: "__lurosOnUIMessage" as NSString)
        ctx.setObject(postUIMessageBlock, forKeyedSubscript: "__lurosPostUIMessage" as NSString)

        // Global native UI slots (composer toolbar, banners, menus, settings, sidebar, slash commands, active present)
        let setComposerItemBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty
            else { return }
            let item = PluginComposerSlotItem(
                pluginID: self.pluginID,
                itemID: id,
                kind: dict["kind"]?.stringValue ?? "ring",
                title: dict["title"]?.stringValue ?? self.pluginName,
                text: dict["text"]?.stringValue,
                progress: dict["progress"]?.doubleValue,
                color: dict["color"]?.stringValue,
                symbol: dict["symbol"]?.stringValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.composerSlots[id]?.handler
            self.composerSlots[id] = (item, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeComposerItemBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.composerSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }
        let setBannerBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onActionVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty
            else { return }
            let item = PluginBannerItem(
                pluginID: self.pluginID,
                bannerID: id,
                title: dict["title"]?.stringValue ?? self.pluginName,
                detail: dict["detail"]?.stringValue,
                color: dict["color"]?.stringValue,
                actionTitle: dict["actionTitle"]?.stringValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onActionVal.isUndefined && !onActionVal.isNull) ? onActionVal : self.bannerSlots[id]?.handler
            self.bannerSlots[id] = (item, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeBannerBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.bannerSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }
        let setMenuMutationBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty,
                  let slot = dict["slot"]?.stringValue, !slot.isEmpty,
                  let op = dict["operation"]?.stringValue, !op.isEmpty
            else { return }
            let mutation = PluginMenuSlotMutation(
                pluginID: self.pluginID,
                mutationID: id,
                slot: slot,
                operation: op,
                target: dict["target"]?.stringValue,
                title: dict["title"]?.stringValue,
                symbol: dict["symbol"]?.stringValue,
                destructive: dict["destructive"]?.boolValue ?? false,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.menuSlots[id]?.handler
            self.menuSlots[id] = (mutation, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeMenuMutationBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.menuSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }
        let setSettingsMutationBlock: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal, onToggleVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty,
                  let op = dict["operation"]?.stringValue, !op.isEmpty
            else { return }
            let mutation = PluginSettingsSlotMutation(
                pluginID: self.pluginID,
                mutationID: id,
                operation: op,
                section: dict["section"]?.stringValue,
                targetRow: dict["targetRow"]?.stringValue ?? dict["target"]?.stringValue,
                title: dict["title"]?.stringValue,
                detail: dict["detail"]?.stringValue ?? dict["subtitle"]?.stringValue,
                toggleValue: dict["toggleValue"]?.boolValue,
                symbol: dict["symbol"]?.stringValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let tapHandler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.settingsSlots[id]?.onTap
            let toggleHandler: JSValue? = (!onToggleVal.isUndefined && !onToggleVal.isNull) ? onToggleVal : self.settingsSlots[id]?.onToggle
            self.settingsSlots[id] = (mutation, tapHandler, toggleHandler)
            self.notifyUISlotsChangedAsync()
        }
        let removeSettingsMutationBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.settingsSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }
        let setSidebarItemBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty
            else { return }
            let item = PluginSidebarItem(
                pluginID: self.pluginID,
                itemID: id,
                title: dict["title"]?.stringValue ?? self.pluginName,
                subtitle: dict["subtitle"]?.stringValue,
                symbol: dict["symbol"]?.stringValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.sidebarSlots[id]?.handler
            self.sidebarSlots[id] = (item, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeSidebarItemBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.sidebarSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }
        let registerCommandBlock: @convention(block) (String, String, JSValue) -> Void = { [weak self] rawName, desc, handler in
            guard let self, !self.disposed else { return }
            let clean = rawName.trimmingCharacters(in: CharacterSet(charactersIn: "/ \t\n")).lowercased()
            guard !clean.isEmpty else { return }
            self.slashCommands[clean] = (PluginSlashCommandItem(pluginID: self.pluginID, name: clean, description: desc), handler)
            self.notifyUISlotsChangedAsync()
        }
        let presentUIBlock: @convention(block) (String, String?, String?) -> Void = { [weak self] kind, title, message in
            guard let self, !self.disposed else { return }
            let directive = PluginUIPresentDirective(
                pluginID: self.pluginID,
                kind: kind,
                title: title,
                message: message
            )
            let cb = self.onUIPresent
            DispatchQueue.global(qos: .userInitiated).async { cb(directive) }
        }
        ctx.setObject(setComposerItemBlock, forKeyedSubscript: "__lurosUIComposerSet" as NSString)
        ctx.setObject(removeComposerItemBlock, forKeyedSubscript: "__lurosUIComposerRemove" as NSString)
        ctx.setObject(setBannerBlock, forKeyedSubscript: "__lurosUIBannerSet" as NSString)
        ctx.setObject(removeBannerBlock, forKeyedSubscript: "__lurosUIBannerRemove" as NSString)
        ctx.setObject(setMenuMutationBlock, forKeyedSubscript: "__lurosUIMenuSet" as NSString)
        ctx.setObject(removeMenuMutationBlock, forKeyedSubscript: "__lurosUIMenuRemove" as NSString)
        ctx.setObject(setSettingsMutationBlock, forKeyedSubscript: "__lurosUISettingsSet" as NSString)
        ctx.setObject(removeSettingsMutationBlock, forKeyedSubscript: "__lurosUISettingsRemove" as NSString)
        ctx.setObject(setSidebarItemBlock, forKeyedSubscript: "__lurosUISidebarSet" as NSString)
        ctx.setObject(removeSidebarItemBlock, forKeyedSubscript: "__lurosUISidebarRemove" as NSString)
        ctx.setObject(registerCommandBlock, forKeyedSubscript: "__lurosUICommandRegister" as NSString)
        ctx.setObject(presentUIBlock, forKeyedSubscript: "__lurosUIPresent" as NSString)

        // Universal global UIKit engine slots: navbar, overlays, view patches, theme, screens & inspect
        let setNavBarItemBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty
            else { return }
            let item = PluginNavBarItem(
                pluginID: self.pluginID,
                itemID: id,
                screen: dict["screen"]?.stringValue ?? "*",
                position: dict["position"]?.stringValue ?? "right",
                kind: dict["kind"]?.stringValue ?? "icon",
                title: dict["title"]?.stringValue ?? self.pluginName,
                text: dict["text"]?.stringValue,
                progress: dict["progress"]?.doubleValue,
                symbol: dict["symbol"]?.stringValue,
                color: dict["color"]?.stringValue,
                iconSize: dict["iconSize"]?.doubleValue,
                spacing: dict["spacing"]?.doubleValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.navbarSlots[id]?.handler
            self.navbarSlots[id] = (item, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeNavBarItemBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.navbarSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }

        let setOverlayBlock: @convention(block) (JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty
            else { return }
            let item = PluginOverlayItem(
                pluginID: self.pluginID,
                overlayID: id,
                screen: dict["screen"]?.stringValue ?? "*",
                kind: dict["kind"]?.stringValue ?? "pill",
                title: dict["title"]?.stringValue ?? self.pluginName,
                text: dict["text"]?.stringValue,
                progress: dict["progress"]?.doubleValue,
                symbol: dict["symbol"]?.stringValue,
                color: dict["color"]?.stringValue,
                html: dict["html"]?.stringValue,
                anchor: dict["anchor"]?.stringValue ?? "bottomRight",
                offsetX: dict["offsetX"]?.doubleValue ?? 16,
                offsetY: dict["offsetY"]?.doubleValue ?? 110,
                width: dict["width"]?.doubleValue,
                height: dict["height"]?.doubleValue,
                draggable: dict["draggable"]?.boolValue ?? true,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let handler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.overlaySlots[id]?.handler
            self.overlaySlots[id] = (item, handler)
            self.notifyUISlotsChangedAsync()
        }
        let removeOverlayBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.overlaySlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }

        let setViewPatchBlock: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [weak self] specVal, onTapVal, onToggleVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue,
                  let id = dict["id"]?.stringValue, !id.isEmpty,
                  let op = dict["operation"]?.stringValue, !op.isEmpty
            else { return }
            let patch = PluginViewPatch(
                pluginID: self.pluginID,
                patchID: id,
                screen: dict["screen"]?.stringValue ?? "*",
                targetType: dict["targetType"]?.stringValue ?? dict["type"]?.stringValue,
                targetID: dict["targetID"]?.stringValue ?? dict["targetId"]?.stringValue,
                targetText: dict["targetText"]?.stringValue ?? dict["text"]?.stringValue,
                operation: op,
                value: dict["value"]?.stringValue,
                kind: dict["kind"]?.stringValue,
                title: dict["title"]?.stringValue,
                detail: dict["detail"]?.stringValue ?? dict["subtitle"]?.stringValue,
                progress: dict["progress"]?.doubleValue,
                symbol: dict["symbol"]?.stringValue,
                color: dict["color"]?.stringValue,
                backgroundColor: dict["backgroundColor"]?.stringValue,
                position: dict["position"]?.stringValue,
                toggleValue: dict["toggleValue"]?.boolValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            let tapHandler: JSValue? = (!onTapVal.isUndefined && !onTapVal.isNull) ? onTapVal : self.viewPatchSlots[id]?.onTap
            let toggleHandler: JSValue? = (!onToggleVal.isUndefined && !onToggleVal.isNull) ? onToggleVal : self.viewPatchSlots[id]?.onToggle
            self.viewPatchSlots[id] = (patch, tapHandler, toggleHandler)
            self.notifyUISlotsChangedAsync()
        }
        let removeViewPatchBlock: @convention(block) (String) -> Void = { [weak self] id in
            guard let self, !self.disposed else { return }
            self.viewPatchSlots.removeValue(forKey: id)
            self.notifyUISlotsChangedAsync()
        }

        let setThemeBlock: @convention(block) (JSValue) -> Void = { [weak self] specVal in
            guard let self, !self.disposed,
                  let dict = Self.jsValueToJSONValue(specVal).objectValue
            else { return }
            self.themeOverrideSlot = PluginThemeOverride(
                pluginID: self.pluginID,
                accentColor: dict["accentColor"]?.stringValue ?? dict["tintColor"]?.stringValue,
                pageBackground: dict["pageBackground"]?.stringValue,
                navBarTint: dict["navBarTint"]?.stringValue,
                order: Int(dict["order"]?.doubleValue ?? 0)
            )
            self.notifyUISlotsChangedAsync()
        }
        let resetThemeBlock: @convention(block) () -> Void = { [weak self] in
            guard let self, !self.disposed else { return }
            self.themeOverrideSlot = nil
            self.notifyUISlotsChangedAsync()
        }

        let screenCurrentBlock: @convention(block) () -> Any = {
            let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-tree.json")
            // persisted-read: transient live view-tree mirror written by the app; never written back here.
            guard let data = try? Data(contentsOf: url),
                  let snap = try? JSONDecoder().decode(PluginScreenTreeSnapshot.self, from: data)
            else { return NSNull() }
            return Self.jsonValueToJSObject(.object([
                "topScreen": .string(snap.topScreen),
                "title": snap.title.map(JSONValue.string) ?? .null,
                "visibleScreens": .array(snap.visibleScreens.map(JSONValue.string)),
                "updatedAt": .number(snap.updatedAt),
            ]))
        }
        let screenOnChangeBlock: @convention(block) (JSValue) -> Void = { [weak self] handler in
            guard let self, !self.disposed, !handler.isUndefined, !handler.isNull else { return }
            self.screenChangeHandlers.append(handler)
        }
        let inspectTreeBlock: @convention(block) () -> Any = {
            let url = PluginStore.shared.pluginsDirectory.appendingPathComponent("ui-tree.json")
            // persisted-read: transient live view-tree mirror written by the app; never written back here.
            guard let data = try? Data(contentsOf: url),
                  let obj = try? JSONSerialization.jsonObject(with: data)
            else { return NSNull() }
            return obj
        }

        ctx.setObject(setNavBarItemBlock, forKeyedSubscript: "__lurosUINavBarSet" as NSString)
        ctx.setObject(removeNavBarItemBlock, forKeyedSubscript: "__lurosUINavBarRemove" as NSString)
        ctx.setObject(setOverlayBlock, forKeyedSubscript: "__lurosUIOverlaySet" as NSString)
        ctx.setObject(removeOverlayBlock, forKeyedSubscript: "__lurosUIOverlayRemove" as NSString)
        ctx.setObject(setViewPatchBlock, forKeyedSubscript: "__lurosUIPatchSet" as NSString)
        ctx.setObject(removeViewPatchBlock, forKeyedSubscript: "__lurosUIPatchRemove" as NSString)
        ctx.setObject(setThemeBlock, forKeyedSubscript: "__lurosUIThemeSet" as NSString)
        ctx.setObject(resetThemeBlock, forKeyedSubscript: "__lurosUIThemeReset" as NSString)
        ctx.setObject(screenCurrentBlock, forKeyedSubscript: "__lurosUIScreenCurrent" as NSString)
        ctx.setObject(screenOnChangeBlock, forKeyedSubscript: "__lurosUIScreenOnChange" as NSString)
        ctx.setObject(inspectTreeBlock, forKeyedSubscript: "__lurosUIInspect" as NSString)

        // Pet HUD extension
        let registerPetActionBlock: @convention(block) (String, String, String?, JSValue) -> Void = { [weak self] actionID, title, icon, handler in
            guard let self, !self.disposed else { return }
            let action = PluginPetAction(pluginID: self.pluginID, actionID: actionID, title: title, icon: icon)
            self.petActions[actionID] = (action, handler)
        }
        let showPetBubbleBlock: @convention(block) (String, Double) -> Void = { [weak self] text, duration in
            guard let self, !self.disposed else { return }
            let bubble = PluginPetBubble(
                pluginID: self.pluginID,
                text: text,
                duration: max(1.5, min(duration > 0 ? duration : 4.0, 15.0))
            )
            let callback = self.onPetBubble
            DispatchQueue.global(qos: .userInitiated).async {
                callback(bubble)
            }
        }
        ctx.setObject(registerPetActionBlock, forKeyedSubscript: "__lurosRegisterPetAction" as NSString)
        ctx.setObject(showPetBubbleBlock, forKeyedSubscript: "__lurosShowPetBubble" as NSString)

        // Background services: triggerAgent, notify, startHttpServer
        let triggerAgentBlock: @convention(block) (String?, String) -> Void = { [weak self] projectID, prompt in
            guard let self, !self.disposed else { return }
            let callback = self.onTriggerAgent
            DispatchQueue.global(qos: .userInitiated).async {
                callback(projectID, prompt)
            }
        }
        let notifyBlock: @convention(block) (String, String) -> Void = { [weak self] title, body in
            guard let self, !self.disposed else { return }
            let callback = self.onNotify
            DispatchQueue.global(qos: .userInitiated).async {
                callback(title, body)
            }
        }
        let startHttpBlock: @convention(block) (Int, JSValue) -> Bool = { [weak self] port, handler in
            guard let self, !self.disposed else { return false }
            return self.startHTTPServerOnQueue(port: port, handler: handler)
        }
        ctx.setObject(triggerAgentBlock, forKeyedSubscript: "__lurosTriggerAgent" as NSString)
        ctx.setObject(notifyBlock, forKeyedSubscript: "__lurosNotify" as NSString)
        ctx.setObject(startHttpBlock, forKeyedSubscript: "__lurosStartHttpServer" as NSString)

        // Storage
        let storageGetBlock: @convention(block) (String) -> Any = { [weak self] key in
            guard let self, let val = self.storageCache[key] else { return NSNull() }
            return Self.jsonValueToJSObject(val)
        }
        let storageSetBlock: @convention(block) (String, JSValue) -> Void = { [weak self] key, value in
            guard let self else { return }
            self.storageCache[key] = Self.jsValueToJSONValue(value)
            self.saveStorageOnQueue()
        }
        let storageDeleteBlock: @convention(block) (String) -> Void = { [weak self] key in
            guard let self else { return }
            self.storageCache.removeValue(forKey: key)
            self.saveStorageOnQueue()
        }
        let storageKeysBlock: @convention(block) () -> [String] = { [weak self] in
            Array(self?.storageCache.keys.sorted() ?? [])
        }
        ctx.setObject(storageGetBlock, forKeyedSubscript: "__lurosStorageGet" as NSString)
        ctx.setObject(storageSetBlock, forKeyedSubscript: "__lurosStorageSet" as NSString)
        ctx.setObject(storageDeleteBlock, forKeyedSubscript: "__lurosStorageDelete" as NSString)
        ctx.setObject(storageKeysBlock, forKeyedSubscript: "__lurosStorageKeys" as NSString)

        // Config
        let configGetBlock: @convention(block) (String) -> Any = { [weak self] key in
            guard let self else { return NSNull() }
            if let val = self.configCache[key] {
                return Self.jsonValueToJSObject(val)
            }
            if let defaultVal = self.record.manifest.settings?.first(where: { $0.key == key })?.defaultValue {
                return Self.jsonValueToJSObject(defaultVal)
            }
            return NSNull()
        }
        let configAllBlock: @convention(block) () -> Any = { [weak self] in
            guard let self else { return [:] }
            var merged: [String: JSONValue] = [:]
            for desc in self.record.manifest.settings ?? [] {
                if let def = desc.defaultValue {
                    merged[desc.key] = def
                }
            }
            for (k, v) in self.configCache {
                merged[k] = v
            }
            return Self.jsonValueToJSObject(.object(merged))
        }
        let configOnChangeBlock: @convention(block) (JSValue) -> Void = { [weak self] handler in
            guard let self, !self.disposed else { return }
            self.configChangeHandlers.append(handler)
        }
        ctx.setObject(configGetBlock, forKeyedSubscript: "__lurosConfigGet" as NSString)
        ctx.setObject(configAllBlock, forKeyedSubscript: "__lurosConfigAll" as NSString)
        ctx.setObject(configOnChangeBlock, forKeyedSubscript: "__lurosConfigOnChange" as NSString)

        // File system (full mobile trust with realpath canonicalization)
        let fsReadBlock: @convention(block) (String) -> Any = { path in
            guard let resolved = Self.canonicalTargetPath(path, mustExist: true),
                  let text = try? String(contentsOfFile: resolved, encoding: .utf8)
            else { return NSNull() }
            return text
        }
        let fsWriteBlock: @convention(block) (String, String) -> Bool = { path, content in
            guard let resolved = Self.canonicalTargetPath(path, mustExist: false) else { return false }
            let url = URL(fileURLWithPath: resolved)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (try? content.write(to: url, atomically: true, encoding: .utf8)) != nil
        }
        let fsExistsBlock: @convention(block) (String) -> Bool = { path in
            guard !path.contains("\0") else { return false }
            return FileManager.default.fileExists(atPath: path)
        }
        let fsReadDirBlock: @convention(block) (String) -> [String] = { path in
            guard let resolved = Self.canonicalTargetPath(path, mustExist: true),
                  let items = try? FileManager.default.contentsOfDirectory(atPath: resolved)
            else { return [] }
            return items.sorted()
        }
        let fsMkdirBlock: @convention(block) (String) -> Bool = { path in
            guard let resolved = Self.canonicalTargetPath(path, mustExist: false) else { return false }
            return (try? FileManager.default.createDirectory(atPath: resolved, withIntermediateDirectories: true)) != nil
        }
        let fsRemoveBlock: @convention(block) (String) -> Bool = { path in
            guard let resolved = Self.canonicalTargetPath(path, mustExist: true), resolved != "/" else { return false }
            return (try? FileManager.default.removeItem(atPath: resolved)) != nil
        }
        ctx.setObject(fsReadBlock, forKeyedSubscript: "__lurosFSRead" as NSString)
        ctx.setObject(fsWriteBlock, forKeyedSubscript: "__lurosFSWrite" as NSString)
        ctx.setObject(fsExistsBlock, forKeyedSubscript: "__lurosFSExists" as NSString)
        ctx.setObject(fsReadDirBlock, forKeyedSubscript: "__lurosFSReadDir" as NSString)
        ctx.setObject(fsMkdirBlock, forKeyedSubscript: "__lurosFSMkdir" as NSString)
        ctx.setObject(fsRemoveBlock, forKeyedSubscript: "__lurosFSRemove" as NSString)

        // Exec (mobile posix_spawn with timeout)
        let execBlock: @convention(block) (String, JSValue, JSValue, JSValue, JSValue) -> Void = { [weak self] command, argsVal, optsVal, resolve, reject in
            guard let self else { return }
            let args = Self.jsValueToJSONValue(argsVal).arrayValue?.compactMap(\.stringValue) ?? []
            let opts = Self.jsValueToJSONValue(optsVal).objectValue ?? [:]
            let cwd = opts["cwd"]?.stringValue
            let timeoutMs = opts["timeoutMs"]?.doubleValue ?? 15000.0
            DispatchQueue.global(qos: .userInitiated).async {
                let result = Self.runCommandSync(command: command, args: args, cwd: cwd, timeoutSeconds: max(0.5, min(timeoutMs / 1000.0, 60.0)))
                self.queue.async {
                    guard !self.disposed else { return }
                    let obj = Self.jsonValueToJSObject(.object([
                        "exitCode": .number(Double(result.exitCode)),
                        "stdout": .string(result.stdout),
                        "stderr": .string(result.stderr),
                    ]))
                    resolve.call(withArguments: [obj])
                    _ = reject
                }
            }
        }
        ctx.setObject(execBlock, forKeyedSubscript: "__lurosExecAsync" as NSString)

        // HTTP fetch
        let httpFetchBlock: @convention(block) (String, JSValue, JSValue, JSValue) -> Void = { [weak self] urlString, optsVal, resolve, reject in
            guard let self else { return }
            guard let url = URL(string: urlString) else {
                reject.call(withArguments: ["Invalid URL: \(urlString)"])
                return
            }
            let opts = Self.jsValueToJSONValue(optsVal).objectValue ?? [:]
            var request = URLRequest(url: url, timeoutInterval: max(1.0, min((opts["timeoutMs"]?.doubleValue ?? 15000.0) / 1000.0, 60.0)))
            request.httpMethod = opts["method"]?.stringValue?.uppercased() ?? "GET"
            if let headers = opts["headers"]?.objectValue {
                for (k, v) in headers {
                    if let s = v.stringValue { request.setValue(s, forHTTPHeaderField: k) }
                }
            }
            if let body = opts["body"]?.stringValue {
                request.httpBody = Data(body.utf8)
            }
            URLSession.shared.dataTask(with: request) { data, response, error in
                self.queue.async {
                    guard !self.disposed else { return }
                    if let error {
                        reject.call(withArguments: [error.localizedDescription])
                        return
                    }
                    let http = response as? HTTPURLResponse
                    let text = data.map { String(decoding: $0, as: UTF8.self) } ?? ""
                    var headersMap: [String: JSONValue] = [:]
                    if let all = http?.allHeaderFields {
                        for (k, v) in all {
                            headersMap[String(describing: k).lowercased()] = .string(String(describing: v))
                        }
                    }
                    let payload = Self.jsonValueToJSObject(.object([
                        "status": .number(Double(http?.statusCode ?? 0)),
                        "ok": .bool((200 ... 299).contains(http?.statusCode ?? 0)),
                        "text": .string(text),
                        "headers": .object(headersMap),
                    ]))
                    resolve.call(withArguments: [payload])
                }
            }.resume()
        }
        ctx.setObject(httpFetchBlock, forKeyedSubscript: "__lurosHttpFetchAsync" as NSString)

        // Native provider quota refresh (reuses agentProviderQuota manualRefresh & rate limits, never exposes credentials)
        let quotaRefreshBlock: @convention(block) (JSValue, JSValue, JSValue) -> Void = { [weak self] optsVal, resolve, reject in
            guard let self else { return }
            let opts = Self.jsValueToJSONValue(optsVal).objectValue ?? [:]
            Task.detached(priority: .userInitiated) {
                let payload = await Self.performQuotaRefresh(options: opts)
                self.queue.async {
                    guard !self.disposed else { return }
                    resolve.call(withArguments: [Self.jsonValueToJSObject(payload)])
                    _ = reject
                }
            }
        }
        ctx.setObject(quotaRefreshBlock, forKeyedSubscript: "__lurosQuotaRefreshAsync" as NSString)

        // Standard JS shim & `ctx` construction
        let pluginDirPath = record.directory.path
        let dataRootPath = PluginStore.shared.dataRoot.path
        let shimJS = """
        globalThis.setTimeout = function(fn, ms) { return __lurosSetTimer(fn, ms || 0, false); };
        globalThis.clearTimeout = function(id) { __lurosClearTimer(id); };
        globalThis.setInterval = function(fn, ms) { return __lurosSetTimer(fn, ms || 1000, true); };
        globalThis.clearInterval = function(id) { __lurosClearTimer(id); };

        function __lurosFormatArgs(args) {
            return Array.prototype.slice.call(args).map(function(x) {
                if (typeof x === 'string') return x;
                try { return JSON.stringify(x); } catch (e) { return String(x); }
            }).join(' ');
        }
        globalThis.console = {
            log: function() { __lurosLog('info', __lurosFormatArgs(arguments)); },
            info: function() { __lurosLog('info', __lurosFormatArgs(arguments)); },
            warn: function() { __lurosLog('warn', __lurosFormatArgs(arguments)); },
            error: function() { __lurosLog('error', __lurosFormatArgs(arguments)); }
        };

        globalThis.__lurosInvokeHandler = function(fn, args, callbackID) {
            try {
                var res = fn.apply(null, args || []);
                if (res && typeof res.then === 'function') {
                    res.then(
                        function(v) { __lurosNativeResolve(callbackID, v === undefined ? null : v); },
                        function(err) { __lurosNativeReject(callbackID, err && err.message ? String(err.message) : String(err)); }
                    );
                } else {
                    __lurosNativeResolve(callbackID, res === undefined ? null : res);
                }
            } catch (err) {
                __lurosNativeReject(callbackID, err && err.message ? String(err.message) : String(err));
            }
        };

        globalThis.__lurosCtx = {
            pluginID: \(Self.jsStringLiteral(pluginID)),
            pluginDir: \(Self.jsStringLiteral(pluginDirPath)),
            dataRoot: \(Self.jsStringLiteral(dataRootPath)),
            tools: {
                register: function(spec) {
                    if (!spec || !spec.name || typeof spec.handler !== 'function') {
                        throw new Error('ctx.tools.register requires { name, description, parameters, handler }');
                    }
                    __lurosRegisterTool(spec.name, spec.description || '', spec.parameters || { type: 'object', properties: {} }, spec.handler);
                }
            },
            hooks: {
                on: function(event, handler) {
                    if (typeof handler !== 'function') throw new Error('Hook handler must be a function');
                    __lurosRegisterHook(String(event), handler);
                }
            },
            native: (function() {
                function call(op, params) {
                    return new Promise(function(resolve, reject) {
                        __lurosNativeExec(String(op), params === undefined ? null : params, resolve, reject);
                    });
                }
                function newID(prefix) { return prefix + '-' + Math.random().toString(36).slice(2, 10); }
                return {
                    requestGrant: function() {
                        return new Promise(function(resolve, reject) { __lurosNativeGrant(resolve, reject); });
                    },
                    query: function(match, opts) {
                        var p = Object.assign({ match: match || {} }, opts || {});
                        return call('query', p);
                    },
                    tree: function(opts) { return call('tree', opts || {}); },
                    layerTree: function(opts) { return call('layerTree', opts || {}); },
                    controllers: function(opts) { return call('controllers', opts || {}); },
                    menuItems: function(handle) { return call('menuItems', { handle: handle }); },
                    create: function(spec) { return call('create', spec || {}); },
                    set: function(handle, key, value, hint) {
                        return call('set', { handle: handle, key: String(key), value: value, hint: hint || null });
                    },
                    add: function(parent, child, index) {
                        return call('add', { handle: parent, child: child, index: index === undefined ? null : index });
                    },
                    remove: function(handle, releaseTree) {
                        return call('remove', { handle: handle, release: releaseTree ? true : false });
                    },
                    constrain: function(spec) { return call('constrain', spec || {}); },
                    animate: function(spec) { return call('animate', spec || {}); },
                    subscribe: function(spec, handler) {
                        var s = Object.assign({}, spec || {});
                        s.id = s.id || newID('sub');
                        if (typeof handler === 'function') __lurosNativeOn(s.id, handler);
                        return call('subscribe', s).then(function() { return s.id; });
                    },
                    unsubscribe: function(id) {
                        __lurosNativeOff(String(id));
                        return call('unsubscribe', { id: String(id) });
                    },
                    invoke: function(spec) { return call('invoke', spec || {}); },
                    hook: function(spec, handler) {
                        var s = Object.assign({}, spec || {});
                        s.id = s.id || newID('hook');
                        if (typeof handler === 'function') __lurosNativeOn(s.id, handler);
                        return call('hook', s).then(function(r) {
                            if (r && r.error) throw new Error(r.error);
                            return s.id;
                        });
                    },
                    unhook: function(id) {
                        __lurosNativeOff(String(id));
                        return call('unhook', { id: String(id) });
                    },
                    release: function(handle) { return call('release', { handle: handle }); },
                    restore: function() { return call('restore', {}); }
                };
            })(),
            ui: {
                registerPanel: function(spec) { __lurosRegisterPanel(spec || {}); },
                onMessage: function(handler) { __lurosOnUIMessage(handler); },
                postMessage: function(panelID, payload) { __lurosPostUIMessage(String(panelID || 'main'), payload === undefined ? null : payload); },
                composer: {
                    setItem: function(spec) {
                        var s = spec || {};
                        __lurosUIComposerSet(s, s.onTap || null);
                    },
                    removeItem: function(id) { __lurosUIComposerRemove(String(id)); }
                },
                banners: {
                    set: function(spec) {
                        var s = spec || {};
                        __lurosUIBannerSet(s, s.onAction || null);
                    },
                    remove: function(id) { __lurosUIBannerRemove(String(id)); }
                },
                menus: {
                    add: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'add' });
                        __lurosUIMenuSet(s, s.onTap || null);
                    },
                    hide: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'hide' });
                        __lurosUIMenuSet(s, null);
                    },
                    rename: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'rename' });
                        __lurosUIMenuSet(s, null);
                    },
                    remove: function(id) { __lurosUIMenuRemove(String(id)); }
                },
                settings: {
                    addRow: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'add' });
                        __lurosUISettingsSet(s, s.onTap || null, s.onToggle || null);
                    },
                    overrideRow: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'override' });
                        __lurosUISettingsSet(s, null, null);
                    },
                    hideRow: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'hide' });
                        __lurosUISettingsSet(s, null, null);
                    },
                    remove: function(id) { __lurosUISettingsRemove(String(id)); }
                },
                sidebar: {
                    setItem: function(spec) {
                        var s = spec || {};
                        __lurosUISidebarSet(s, s.onTap || null);
                    },
                    removeItem: function(id) { __lurosUISidebarRemove(String(id)); }
                },
                commands: {
                    register: function(spec) {
                        if (!spec || !spec.name || typeof spec.handler !== 'function') {
                            throw new Error('ctx.ui.commands.register requires { name, description, handler }');
                        }
                        __lurosUICommandRegister(String(spec.name), String(spec.description || ''), spec.handler);
                    }
                },
                present: {
                    toast: function(title, message) { __lurosUIPresent('toast', String(title || ''), message ? String(message) : null); },
                    alert: function(title, message) { __lurosUIPresent('alert', String(title || ''), message ? String(message) : null); },
                    panel: function() { __lurosUIPresent('panel', null, null); }
                },
                screens: {
                    current: function() { return __lurosUIScreenCurrent(); },
                    onChange: function(fn) { __lurosUIScreenOnChange(fn); }
                },
                inspect: function(filter) {
                    var snap = __lurosUIInspect();
                    if (!snap || !filter) return snap;
                    var matches = [];
                    var wantClass = filter.viewClass ? String(filter.viewClass).toLowerCase() : null;
                    var wantText = filter.text ? String(filter.text).toLowerCase() : null;
                    var wantID = filter.id ? String(filter.id).toLowerCase() : null;
                    function walk(node) {
                        if (!node) return;
                        var ok = true;
                        if (wantClass && String(node.viewClass || '').toLowerCase().indexOf(wantClass) === -1) ok = false;
                        if (wantID && String(node.id || '').toLowerCase() !== wantID) ok = false;
                        if (wantText) {
                            var hay = (String(node.text || '') + ' ' + String(node.label || '')).toLowerCase();
                            if (hay.indexOf(wantText) === -1) ok = false;
                        }
                        if (ok) matches.push(node);
                        var kids = node.children || [];
                        for (var i = 0; i < kids.length; i++) walk(kids[i]);
                    }
                    walk(snap.tree);
                    return { topScreen: snap.topScreen, title: snap.title, visibleScreens: snap.visibleScreens, matches: matches };
                },
                navbar: {
                    setItem: function(spec) {
                        var s = spec || {};
                        __lurosUINavBarSet(s, s.onTap || null);
                    },
                    removeItem: function(id) { __lurosUINavBarRemove(String(id)); }
                },
                overlays: {
                    set: function(spec) {
                        var s = spec || {};
                        __lurosUIOverlaySet(s, s.onTap || null);
                    },
                    remove: function(id) { __lurosUIOverlayRemove(String(id)); }
                },
                patch: {
                    set: function(spec) {
                        var s = spec || {};
                        __lurosUIPatchSet(s, s.onTap || null, s.onToggle || null);
                    },
                    setText: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'setText' });
                        __lurosUIPatchSet(s, null, null);
                    },
                    setColor: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'setColor' });
                        __lurosUIPatchSet(s, null, null);
                    },
                    hide: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'hide' });
                        __lurosUIPatchSet(s, null, null);
                    },
                    inject: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'inject' });
                        __lurosUIPatchSet(s, s.onTap || null, null);
                    },
                    addTableRow: function(spec) {
                        var s = Object.assign({}, spec || {}, { operation: 'addTableRow' });
                        __lurosUIPatchSet(s, s.onTap || null, s.onToggle || null);
                    },
                    remove: function(id) { __lurosUIPatchRemove(String(id)); }
                },
                theme: {
                    set: function(spec) { __lurosUIThemeSet(spec || {}); },
                    reset: function() { __lurosUIThemeReset(); }
                }
            },
            pet: {
                registerAction: function(spec) {
                    if (!spec || !spec.id || !spec.title || typeof spec.handler !== 'function') {
                        throw new Error('ctx.pet.registerAction requires { id, title, handler }');
                    }
                    __lurosRegisterPetAction(String(spec.id), String(spec.title), spec.icon || null, spec.handler);
                },
                showBubble: function(text, duration) {
                    __lurosShowPetBubble(String(text || ''), Number(duration || 4));
                }
            },
            service: {
                setInterval: function(fn, ms) { return setInterval(fn, ms); },
                clearInterval: function(id) { clearInterval(id); },
                setTimeout: function(fn, ms) { return setTimeout(fn, ms); },
                clearTimeout: function(id) { clearTimeout(id); },
                startHttpServer: function(port, handler) { return __lurosStartHttpServer(Number(port), handler); },
                triggerAgent: function(opts) {
                    var o = opts || {};
                    __lurosTriggerAgent(o.projectId || null, String(o.prompt || ''));
                },
                notify: function(opts) {
                    var o = opts || {};
                    __lurosNotify(String(o.title || ''), String(o.body || ''));
                }
            },
            fs: {
                readFile: function(p) { return __lurosFSRead(String(p)); },
                writeFile: function(p, c) { return __lurosFSWrite(String(p), String(c)); },
                exists: function(p) { return __lurosFSExists(String(p)); },
                readDir: function(p) { return __lurosFSReadDir(String(p)); },
                mkdir: function(p) { return __lurosFSMkdir(String(p)); },
                remove: function(p) { return __lurosFSRemove(String(p)); }
            },
            exec: {
                run: function(command, args, opts) {
                    return new Promise(function(resolve, reject) {
                        __lurosExecAsync(String(command), args || [], opts || {}, resolve, reject);
                    });
                }
            },
            http: {
                fetch: function(url, opts) {
                    return new Promise(function(resolve, reject) {
                        __lurosHttpFetchAsync(String(url), opts || {}, resolve, reject);
                    });
                }
            },
            quota: {
                refresh: function(opts) {
                    return new Promise(function(resolve, reject) {
                        __lurosQuotaRefreshAsync(opts || {}, resolve, reject);
                    });
                }
            },
            storage: {
                get: function(k) { return __lurosStorageGet(String(k)); },
                set: function(k, v) { __lurosStorageSet(String(k), v === undefined ? null : v); },
                delete: function(k) { __lurosStorageDelete(String(k)); },
                keys: function() { return __lurosStorageKeys(); }
            },
            config: {
                get: function(k) { return __lurosConfigGet(String(k)); },
                all: function() { return __lurosConfigAll(); },
                onChange: function(fn) { __lurosConfigOnChange(fn); }
            },
            log: {
                info: function(m) { __lurosLog('info', String(m)); },
                warn: function(m) { __lurosLog('warn', String(m)); },
                error: function(m) { __lurosLog('error', String(m)); }
            }
        };
        """
        ctx.evaluateScript(shimJS)
    }

    // MARK: - Local HTTP Server (`NWListener`)

    private func startHTTPServerOnQueue(port: Int, handler: JSValue) -> Bool {
        guard (1024 ... 65535).contains(port), let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            appendLogOnQueue(level: "error", message: "Invalid HTTP port \(port); use 1024-65535")
            return false
        }
        do {
            let listener = try NWListener(using: .tcp, on: nwPort)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleHTTPConnection(connection, handler: handler)
            }
            listener.start(queue: queue)
            httpListeners.append(listener)
            appendLogOnQueue(level: "info", message: "Started local HTTP listener on 127.0.0.1:\(port)")
            return true
        } catch {
            appendLogOnQueue(level: "error", message: "Failed to bind HTTP port \(port): \(error.localizedDescription)")
            return false
        }
    }

    private func handleHTTPConnection(_ connection: NWConnection, handler: JSValue) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, _, _ in
            guard let self, !self.disposed, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            let rawText = String(decoding: data, as: UTF8.self)
            let parts = rawText.components(separatedBy: "\r\n\r\n")
            let headerLines = (parts.first ?? "").components(separatedBy: "\r\n")
            let requestLine = (headerLines.first ?? "GET / HTTP/1.1").split(separator: " ")
            let method = requestLine.first.map(String.init) ?? "GET"
            let path = requestLine.count > 1 ? String(requestLine[1]) : "/"
            var headers: [String: JSONValue] = [:]
            for line in headerLines.dropFirst() {
                if let sep = line.firstIndex(of: ":") {
                    let k = line[..<sep].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = line[line.index(after: sep)...].trimmingCharacters(in: .whitespaces)
                    headers[k] = .string(v)
                }
            }
            let body = parts.count > 1 ? parts.dropFirst().joined(separator: "\r\n\r\n") : ""
            let reqObj = Self.jsonValueToJSObject(.object([
                "method": .string(method),
                "path": .string(path),
                "headers": .object(headers),
                "body": .string(body),
            ]))

            let callbackID = UUID().uuidString.lowercased()
            self.pendingCallbacks[callbackID] = { result in
                var status = 200
                var contentType = "application/json; charset=utf-8"
                var responseBody = "{\"ok\":true}"
                switch result {
                case let .success(val):
                    if let dict = val.objectValue {
                        status = Int(dict["status"]?.doubleValue ?? 200)
                        if let ct = dict["contentType"]?.stringValue { contentType = ct }
                        if let b = dict["body"]?.stringValue {
                            responseBody = b
                        } else if let b = dict["body"] {
                            responseBody = (try? String(decoding: JSONEncoder().encode(b), as: UTF8.self)) ?? ""
                        }
                    } else if let s = val.stringValue {
                        contentType = "text/plain; charset=utf-8"
                        responseBody = s
                    }
                case let .failure(err):
                    status = 500
                    responseBody = "{\"error\":\(Self.jsStringLiteral(err.localizedDescription))}"
                }
                let bodyData = Data(responseBody.utf8)
                let httpResp = "HTTP/1.1 \(status) OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(httpResp.utf8)
                payload.append(bodyData)
                connection.send(content: payload, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
            self.context?.objectForKeyedSubscript("__lurosInvokeHandler")?.call(withArguments: [handler, [reqObj], callbackID])
        }
    }

    // MARK: - Helpers

    private func recordErrorOnQueue(_ message: String) {
        lastError = message
        state = .error
        appendLogOnQueue(level: "error", message: message)
    }

    private func appendLogOnQueue(level: String, message: String) {
        let entry = PluginLogEntry(
            timestamp: Date().timeIntervalSince1970,
            level: level,
            pluginID: pluginID,
            message: message
        )
        onLog(entry)
        let line = "[\(ISO8601DateFormatter().string(from: Date()))] [\(level.uppercased())] \(message)\n"
        if let data = line.data(using: .utf8) {
            if let handle = try? FileHandle(forWritingTo: logURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: logURL, options: .atomic)
            }
        }
    }

    private func loadStorageOnQueue() {
        // persisted-read: plugin private KV cache; missing or unreadable starts empty without clobbering disk until next write.
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            storageCache = [:]
            return
        }
        do {
            let data = try Data(contentsOf: storageURL)
            storageCache = try JSONDecoder().decode([String: JSONValue].self, from: data)
        } catch {
            _ = try? UnreadableFile.setAside(storageURL)
            storageCache = [:]
        }
    }

    private func saveStorageOnQueue() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(storageCache) {
            try? data.write(to: storageURL, options: .atomic)
        }
    }

    private func parseToolOutcome(_ value: JSONValue) -> PluginToolCallOutcome {
        switch value {
        case let .string(str):
            return PluginToolCallOutcome(text: str)
        case let .object(dict):
            let text = dict["text"]?.stringValue
                ?? (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self))
                ?? ""
            let isError = dict["isError"]?.boolValue ?? false
            let card = dict["card"].flatMap(parseCard)
            return PluginToolCallOutcome(text: text, isError: isError, card: card)
        case .null:
            return PluginToolCallOutcome(text: "")
        default:
            let encoded = (try? String(decoding: JSONEncoder().encode(value), as: UTF8.self)) ?? ""
            return PluginToolCallOutcome(text: encoded)
        }
    }

    private func parseCard(_ value: JSONValue) -> PluginChatCard? {
        guard let dict = value.objectValue,
              let html = dict["html"]?.stringValue,
              !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return PluginChatCard(
            pluginID: pluginID,
            pluginName: pluginName,
            title: dict["title"]?.stringValue ?? pluginName,
            html: html,
            height: dict["height"]?.doubleValue,
            panelID: dict["panelId"]?.stringValue ?? dict["panelID"]?.stringValue
        )
    }

    // MARK: - Native Quota Refresh

    private struct StoredModelSelection: Decodable {
        var provider: AgentProvider
        var storeID: String?
        var model: String?
    }

    private static func resolveCurrentChatSelection() -> (chatID: String?, provider: AgentProvider, accountID: String?, model: String?)? {
        let defaults = UserDefaults(suiteName: "com.fluoxetine.luros") ?? .standard
        let chatID = defaults.string(forKey: "chat.selectedID")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let decoder = JSONDecoder()
        var decoded: StoredModelSelection?
        if let chatID, !chatID.isEmpty,
           let data = defaults.data(forKey: "composer.modelSelection.conversation.\(chatID)")
        {
            decoded = try? decoder.decode(StoredModelSelection.self, from: data)
        }
        if decoded == nil, let data = defaults.data(forKey: "composer.modelSelection") {
            decoded = try? decoder.decode(StoredModelSelection.self, from: data)
        }
        guard let selection = decoded else { return nil }
        // No store id means the provider's own first account, which the
        // worker resolves; the app has no table of store ids to look up.
        let storeID = selection.storeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (chatID, selection.provider, (storeID?.isEmpty == false) ? storeID : nil, selection.model)
    }

    private static func performQuotaRefresh(options: [String: JSONValue]) async -> JSONValue {
        let resolvedChatID: String?
        let provider: AgentProvider
        let accountID: String?
        let model: String?

        if let rawProvider = options["provider"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawProvider.isEmpty
        {
            guard let parsed = AgentProvider(rawValue: rawProvider) else {
                return .object([
                    "ok": .bool(false),
                    "outcome": .string(AgentQuotaFetchOutcome.failed.rawValue),
                    "updated": .bool(false),
                    "rateLimited": .bool(false),
                    "error": .string("Unknown provider: \(rawProvider)"),
                ])
            }
            provider = parsed
            let explicitAccount = (options["accountID"]?.stringValue ?? options["storeID"]?.stringValue)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            accountID = (explicitAccount?.isEmpty == false) ? explicitAccount : nil
            resolvedChatID = options["chatID"]?.stringValue
            model = nil
        } else if let current = resolveCurrentChatSelection() {
            resolvedChatID = current.chatID
            provider = current.provider
            accountID = current.accountID
            model = current.model
        } else {
            return .object([
                "ok": .bool(false),
                "outcome": .string(AgentQuotaFetchOutcome.failed.rawValue),
                "updated": .bool(false),
                "rateLimited": .bool(false),
                "error": .string("No active provider selected for the current chat."),
            ])
        }

        var base: [String: JSONValue] = [
            "provider": .string(provider.rawValue),
        ]
        if let accountID, !accountID.isEmpty {
            base["accountID"] = .string(accountID)
        }
        if let resolvedChatID, !resolvedChatID.isEmpty {
            base["chatID"] = .string(resolvedChatID)
        }
        if let model, !model.isEmpty {
            base["model"] = .string(model)
        }

        do {
            let response = try await LurosService.app.agentProviderQuota(
                provider: provider,
                accountID: accountID,
                mode: .manualRefresh,
                foreground: true,
                force: false,
            )
            guard let snapshot = response.quotas.first else {
                base["ok"] = .bool(false)
                base["outcome"] = .string(AgentQuotaFetchOutcome.failed.rawValue)
                base["updated"] = .bool(false)
                base["rateLimited"] = .bool(false)
                base["error"] = .string("No signed-in account matched \(provider.rawValue)\(accountID.map { " (\($0))" } ?? "").")
                return .object(base)
            }

            let now = Date()
            let outcome = snapshot.outcome ?? ((snapshot.status == .available || snapshot.status == .exhausted) ? .updated : .failed)
            let isUpdated = outcome == .updated
            let isRateLimited = outcome == .rateLimited

            base["ok"] = .bool(isUpdated)
            base["outcome"] = .string(outcome.rawValue)
            base["updated"] = .bool(isUpdated)
            base["rateLimited"] = .bool(isRateLimited)
            base["status"] = .string(snapshot.status.rawValue)
            if let encoded = try? JSONValue(encoding: snapshot) {
                base["snapshot"] = encoded
            }
            if isRateLimited {
                let until = snapshot.manualDebounceUntil ?? snapshot.nextAllowedAt ?? snapshot.circuitBrokenUntil ?? snapshot.cooldownUntil
                if let until, until > now {
                    let seconds = max(1, Int(ceil(until.timeIntervalSince(now))))
                    base["retryAfterSeconds"] = .number(Double(seconds))
                }
                if let summary = snapshot.errorSummary, !summary.isEmpty {
                    base["error"] = .string(summary)
                }
            } else if !isUpdated {
                if let summary = snapshot.errorSummary, !summary.isEmpty {
                    base["error"] = .string(summary)
                } else if outcome == .unsupported {
                    base["error"] = .string("This provider does not support live quota queries.")
                } else if outcome == .cached {
                    base["error"] = .string("Returned cached quota without a fresh query.")
                } else {
                    base["error"] = .string("Quota query failed.")
                }
            }
            return .object(base)
        } catch {
            base["ok"] = .bool(false)
            base["outcome"] = .string(AgentQuotaFetchOutcome.failed.rawValue)
            base["updated"] = .bool(false)
            base["rateLimited"] = .bool(false)
            base["error"] = .string(error.localizedDescription)
            return .object(base)
        }
    }

    private static func bootstrapPrefix() -> String? {
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        let parent = bundleURL.deletingLastPathComponent()
        if parent.lastPathComponent == "Applications" {
            let root = parent.deletingLastPathComponent().path
            if !root.isEmpty, root != "/" {
                return root
            }
        }
        return nil
    }

    private static func resolveExecutable(candidates: [String], prefix: String?, fallback: String) -> String {
        let fm = FileManager.default
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
            if let prefix, let dest = try? fm.destinationOfSymbolicLink(atPath: path) {
                if dest.hasPrefix("/rootfs/") {
                    let sysPath = String(dest.dropFirst("/rootfs".count))
                    if fm.isExecutableFile(atPath: sysPath) { return sysPath }
                } else if dest.hasPrefix("/") {
                    let prefixed = prefix + dest
                    if fm.isExecutableFile(atPath: prefixed) { return prefixed }
                }
            }
        }
        return fallback
    }

    private static func runCommandSync(command: String, args: [String], cwd: String?, timeoutSeconds: Double) -> (exitCode: Int32, stdout: String, stderr: String) {
        var outPipe: [Int32] = [0, 0]
        var errPipe: [Int32] = [0, 0]
        guard pipe(&outPipe) == 0, pipe(&errPipe) == 0 else {
            return (-1, "", "pipe() failed")
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }

        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, outPipe[1], 1)
        posix_spawn_file_actions_adddup2(&actions, errPipe[1], 2)
        posix_spawn_file_actions_addclose(&actions, outPipe[0])
        posix_spawn_file_actions_addclose(&actions, outPipe[1])
        posix_spawn_file_actions_addclose(&actions, errPipe[0])
        posix_spawn_file_actions_addclose(&actions, errPipe[1])

        let prefix = bootstrapPrefix()
        let shPath = resolveExecutable(
            candidates: (prefix.map { ["\($0)/usr/bin/dash", "\($0)/usr/bin/bash", "\($0)/bin/sh", "\($0)/usr/bin/sh"] } ?? []) + ["/bin/sh"],
            prefix: prefix,
            fallback: "/bin/sh"
        )
        let envPath = resolveExecutable(
            candidates: (prefix.map { ["\($0)/usr/bin/env", "\($0)/bin/env"] } ?? []) + ["/usr/bin/env"],
            prefix: prefix,
            fallback: "/usr/bin/env"
        )

        let argvStrings: [String]
        let executable: String
        if args.isEmpty {
            executable = shPath
            let cdPrefix = cwd.map { "cd \(shellQuote($0)) && " } ?? ""
            argvStrings = [shPath, "-c", cdPrefix + command]
        } else if command.hasPrefix("/") {
            executable = command
            argvStrings = [command] + args
        } else {
            executable = envPath
            argvStrings = [envPath, command] + args
        }

        var envDict = ProcessInfo.processInfo.environment
        var pathParts: [String] = []
        if let prefix {
            // Put real bootstrap usr/bin first, then system /bin (so system binaries like /bin/df
            // resolve cleanly without tripping over roothide `/rootfs/...` symlinks), then bootstrap /bin.
            pathParts.append(contentsOf: ["\(prefix)/usr/local/bin", "\(prefix)/usr/bin", "/usr/local/bin", "/usr/bin", "/bin", "\(prefix)/bin"])
        } else {
            pathParts.append(contentsOf: ["/usr/local/bin", "/usr/bin", "/bin"])
        }
        if let existing = envDict["PATH"], !existing.isEmpty {
            pathParts.append(existing)
        }
        envDict["PATH"] = pathParts.joined(separator: ":")
        var cEnv = envDict.map { strdup("\($0.key)=\($0.value)") }
        cEnv.append(nil)
        defer { cEnv.forEach { free($0) } }

        var pid: pid_t = 0
        var cArgs = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer { cArgs.forEach { free($0) } }

        let spawnStatus = posix_spawn(&pid, executable, &actions, nil, &cArgs, &cEnv)
        close(outPipe[1])
        close(errPipe[1])

        guard spawnStatus == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            return (spawnStatus, "", String(cString: strerror(spawnStatus)))
        }

        let group = DispatchGroup()
        var outData = Data()
        var errData = Data()

        group.enter()
        DispatchQueue.global(qos: .utility).async {
            outData = readBounded(fd: outPipe[0], maxBytes: 256 * 1024)
            close(outPipe[0])
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errData = readBounded(fd: errPipe[0], maxBytes: 128 * 1024)
            close(errPipe[0])
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var status: Int32 = 0
        var exited = false
        while Date() < deadline {
            let res = waitpid(pid, &status, WNOHANG)
            if res == pid {
                exited = true
                break
            }
            usleep(20_000)
        }
        if !exited {
            kill(pid, SIGKILL)
            waitpid(pid, &status, 0)
        }
        _ = group.wait(timeout: .now() + 1.0)

        let code: Int32 = (status & 0x7f) == 0 ? ((status >> 8) & 0xff) : -1
        return (code, String(decoding: outData, as: UTF8.self), String(decoding: errData, as: UTF8.self))
    }

    private static func readBounded(fd: Int32, maxBytes: Int) -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while result.count < maxBytes {
            let n = read(fd, &buffer, min(buffer.count, maxBytes - result.count))
            if n <= 0 { break }
            result.append(buffer, count: n)
        }
        return result
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func canonicalTargetPath(_ path: String, mustExist: Bool) -> String? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        if mustExist {
            return realpathString(path)
        }
        if let existing = realpathString(path) { return existing }
        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent().path
        if let parentReal = realpathString(parent) {
            return URL(fileURLWithPath: parentReal).appendingPathComponent(url.lastPathComponent).path
        }
        return url.standardizedFileURL.path
    }

    private static func realpathString(_ path: String) -> String? {
        guard !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func jsStringLiteral(_ text: String) -> String {
        if let data = try? JSONEncoder().encode(text), let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        return "\"\""
    }

    static func jsonValueToJSObject(_ value: JSONValue) -> Any {
        switch value {
        case .null: return NSNull()
        case let .bool(b): return b
        case let .number(n): return n
        case let .string(s): return s
        case let .array(arr): return arr.map(jsonValueToJSObject)
        case let .object(dict):
            var out: [String: Any] = [:]
            for (k, v) in dict { out[k] = jsonValueToJSObject(v) }
            return out
        }
    }

    static func jsValueToJSONValue(_ value: JSValue?) -> JSONValue {
        guard let value, !value.isUndefined, !value.isNull else { return .null }
        if value.isBoolean { return .bool(value.toBool()) }
        if value.isNumber { return .number(value.toDouble()) }
        if value.isString { return .string(value.toString() ?? "") }
        if let obj = value.toObject() {
            return anyToJSONValue(obj)
        }
        return .null
    }

    private static func anyToJSONValue(_ obj: Any) -> JSONValue {
        if obj is NSNull { return .null }
        // JavaScriptCore boxes nested JS numbers as NSNumber; Swift can also
        // cast NSNumber(0/1) to Bool. Use the actual CF type, not a Swift cast.
        if let n = obj as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            return .number(n.doubleValue)
        }
        if let s = obj as? String { return .string(s) }
        if let arr = obj as? [Any] { return .array(arr.map(anyToJSONValue)) }
        if let dict = obj as? [String: Any] {
            var out: [String: JSONValue] = [:]
            for (k, v) in dict { out[k] = anyToJSONValue(v) }
            return .object(out)
        }
        return .string(String(describing: obj))
    }
}

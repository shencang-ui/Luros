import LurosCore
import LurosProtocol
import ObjectiveC.runtime
import UIKit

/// App-side executor for the plugin `native` capability. Runs on the main
/// actor; every mutation is tagged with the owning plugin so disabling,
/// uninstalling, revoking the grant or flipping the master switch restores
/// everything (swizzles, injected views, constraints, observers, handles).
@MainActor
final class PluginNativeExecutor {
    static let shared = PluginNativeExecutor()

    /// (pluginID, subscriptionOrHookID, payload) → host → JS.
    var onEvent: ((String, String, JSONValue) -> Void)?
    var onLog: ((String, String, String) -> Void)?
    var windows: () -> [UIWindow] = { UIApplication.shared.windows }
    /// App-provided factory for Swift `UIViewController` subclasses whose Swift
    /// `init()` is not bridged as ObjC `initWithNibName:bundle:`.
    var createCustomObject: ((String) -> NSObject?)?

    private var nextHandle: Int64 = 1
    private var created: [Int64: NSObject] = [:]
    private var queried = NSMapTable<NSNumber, NSObject>.strongToWeakObjects()
    private var ownedByPlugin: [String: Set<Int64>] = [:]
    private var handleOwners: [Int64: String] = [:]
    private struct ResourceID: Hashable {
        let pluginID: String
        let id: String
    }
    private struct PropertyID: Hashable {
        let object: ObjectIdentifier
        let key: String
    }
    private struct PropertyEdit {
        weak var target: NSObject?
        let owner: String
        let undo: (NSObject) -> Void
    }
    private var propertyEdits: [PropertyID: PropertyEdit] = [:]
    private var propertyOrder: [PropertyID] = []
    private var injected: [(pluginID: String, view: UIView)] = []
    private var injectedLayers: [(pluginID: String, layer: CALayer)] = []
    private var retainedMenuActions: [String: [UIKit.UIAction]] = [:]
    private var constraints: [(pluginID: String, handle: Int64, constraint: NSLayoutConstraint)] = []
    private var subscriptions: [ResourceID: Subscription] = [:]
    private var opStamps: [String: [TimeInterval]] = [:]

    private let objectCap = 256
    private let opsPerSecond = 60.0

    private final class Subscription {
        let pluginID: String
        let handle: Int64?
        let remove: () -> Void
        init(pluginID: String, handle: Int64?, remove: @escaping () -> Void) {
            self.pluginID = pluginID
            self.handle = handle
            self.remove = remove
        }
    }

    private init() {
        PluginNativeSwizzle.shared.onFire = { [weak self] pluginID, hookID, target, args in
            guard let self else { return }
            var payload: [String: JSONValue] = ["args": .array(args)]
            if let target {
                let handle = self.register(target, pluginID: pluginID, weak: true)
                if handle >= 0 { payload["self"] = .number(Double(handle)) }
                payload["class"] = .string(NSStringFromClass(type(of: target)))
            }
            self.onEvent?(pluginID, hookID, .object(payload))
        }
    }

    // MARK: Entry

    func execute(pluginID: String, op: String, params: JSONValue) async throws -> JSONValue {
        guard PluginStore.shared.nativeMasterEnabled else {
            throw LurosError(.unavailable, "Native capability is turned off")
        }
        guard PluginStore.shared.nativeGranted(pluginID: pluginID) else {
            throw LurosError(.unavailable, "Plugin has not been granted the native capability")
        }
        guard rateAllow(pluginID) else {
            throw LurosError(.unavailable, "Native op rate limit exceeded")
        }
        let obj = params.objectValue ?? [:]
        switch op {
        case PluginNativeOp.query: return try query(pluginID: pluginID, obj)
        case PluginNativeOp.tree: return try tree(pluginID: pluginID, obj)
        case PluginNativeOp.layerTree: return try layerTree(pluginID: pluginID, obj)
        case PluginNativeOp.controllers: return controllers(pluginID: pluginID, obj)
        case PluginNativeOp.menuItems: return try await menuItems(pluginID: pluginID, obj)
        case PluginNativeOp.create: return try create(pluginID: pluginID, obj)
        case PluginNativeOp.set: return try set(pluginID: pluginID, obj)
        case PluginNativeOp.add: return try add(pluginID: pluginID, obj)
        case PluginNativeOp.remove: return try remove(pluginID: pluginID, obj)
        case PluginNativeOp.constrain: return try constrain(pluginID: pluginID, obj)
        case PluginNativeOp.animate: return try animate(pluginID: pluginID, obj)
        case PluginNativeOp.subscribe: return try subscribe(pluginID: pluginID, obj)
        case PluginNativeOp.unsubscribe: return unsubscribe(pluginID: pluginID, obj)
        case PluginNativeOp.invoke: return try invoke(pluginID: pluginID, obj)
        case PluginNativeOp.hook: return hook(pluginID: pluginID, obj)
        case PluginNativeOp.unhook: return unhook(pluginID: pluginID, obj)
        case PluginNativeOp.release: return release(pluginID: pluginID, obj)
        case PluginNativeOp.restore:
            restore(pluginID: pluginID)
            return .object(["ok": .bool(true)])
        default:
            throw LurosError(.badRequest, "Unknown native op \(op)")
        }
    }

    /// Restore everything a plugin owns. Called on disable/uninstall/revoke and
    /// by the master switch (for every plugin).
    @objc dynamic func restore(pluginID: String) {
        PluginNativeSwizzle.shared.restore(pluginID: pluginID)
        for sub in subscriptions.values where sub.pluginID == pluginID { sub.remove() }
        subscriptions = subscriptions.filter { $0.value.pluginID != pluginID }
        for entry in constraints where entry.pluginID == pluginID { entry.constraint.isActive = false }
        constraints.removeAll { $0.pluginID == pluginID }
        restoreProperties(pluginID: pluginID)
        for entry in injected where entry.pluginID == pluginID { entry.view.removeFromSuperview() }
        injected.removeAll { $0.pluginID == pluginID }
        for entry in injectedLayers where entry.pluginID == pluginID { entry.layer.removeFromSuperlayer() }
        injectedLayers.removeAll { $0.pluginID == pluginID }
        retainedMenuActions[pluginID] = nil
        for handle in handleOwners.keys.filter({ handleOwners[$0] == pluginID }) { forget(handle, pluginID: pluginID) }
        ownedByPlugin[pluginID] = nil
        opStamps[pluginID] = nil
        onLog?(pluginID, "info", "native: restored plugin UI changes")
    }

    @objc dynamic func restoreAll() {
        PluginNativeSwizzle.shared.restoreAll()
        for sub in subscriptions.values { sub.remove() }
        subscriptions.removeAll()
        for entry in injected { entry.view.removeFromSuperview() }
        injected.removeAll()
        for entry in injectedLayers { entry.layer.removeFromSuperlayer() }
        injectedLayers.removeAll()
        retainedMenuActions.removeAll()
        for entry in constraints { entry.constraint.isActive = false }
        constraints.removeAll()
        restoreProperties()
        created.removeAll()
        queried.removeAllObjects()
        handleOwners.removeAll()
        ownedByPlugin.removeAll()
        opStamps.removeAll()
    }

    /// Drop everything belonging to plugins that are no longer enabled and
    /// granted, or when the master switch is off. Covers disables that arrive
    /// from the standalone host rather than from app-side Settings.
    @objc dynamic func sweepRestores() {
        let state = PluginStore.shared.readState()
        guard state.nativeMasterOn else {
            restoreAll()
            return
        }
        var owned = Set(handleOwners.values)
        owned.formUnion(propertyEdits.values.map(\.owner))
        owned.formUnion(injectedLayers.map(\.pluginID))
        owned.formUnion(injected.map(\.pluginID))
        owned.formUnion(subscriptions.values.map(\.pluginID))
        owned.formUnion(PluginNativeSwizzle.shared.pluginIDs)
        for pluginID in owned {
            let entry = state.entry(for: pluginID)
            if entry?.enabled != true || entry?.nativeGranted != true {
                restore(pluginID: pluginID)
            }
        }
    }

    // MARK: Handles & quotas

    private func register(_ object: NSObject, pluginID: String, weak: Bool = false) -> Int64 {
        let handle = nextHandle
        nextHandle += 1
        if weak {
            queried.setObject(object, forKey: NSNumber(value: handle))
        } else {
            guard (ownedByPlugin[pluginID]?.count ?? 0) < objectCap else { return -1 }
            created[handle] = object
            ownedByPlugin[pluginID, default: []].insert(handle)
        }
        handleOwners[handle] = pluginID
        return handle
    }

    private func resolve(_ handle: Int64, pluginID: String) -> NSObject? {
        guard handleOwners[handle] == pluginID,
              let object = created[handle] ?? queried.object(forKey: NSNumber(value: handle)),
              canAddress(object, pluginID: pluginID) else { return nil }
        return object
    }

    private func forget(_ handle: Int64, pluginID: String) {
        guard handleOwners[handle] == pluginID else { return }
        handleOwners[handle] = nil
        created[handle] = nil
        queried.removeObject(forKey: NSNumber(value: handle))
        ownedByPlugin[pluginID]?.remove(handle)
    }

    private func numberHandle(_ value: JSONValue?) -> Int64? {
        guard case let .number(number) = value else { return nil }
        return Int64(exactly: number)
    }

    private func handleJSON(_ obj: [String: JSONValue]) -> Int64? { numberHandle(obj["handle"]) }

    private func unavailableHandle(_ handle: Int64?) -> LurosError {
        LurosError(.badRequest, "Handle \(handle.map(String.init) ?? "(invalid)") is not live or belongs to another plugin")
    }

    private func canAddress(_ object: NSObject, pluginID: String) -> Bool {
        let layer = (object as? UIView)?.layer ?? (object as? CALayer)
        var cursor = layer
        while let current = cursor {
            if injectedLayers.contains(where: { $0.layer === current && $0.pluginID != pluginID })
                || injected.contains(where: { $0.view.layer === current && $0.pluginID != pluginID }) {
                return false
            }
            cursor = current.superlayer
        }
        return true
    }

    private func isInjection(_ object: NSObject, pluginID: String) -> Bool {
        injected.contains { $0.view === object && $0.pluginID == pluginID }
            || injectedLayers.contains { $0.layer === object && $0.pluginID == pluginID }
    }

    private func rateAllow(_ pluginID: String) -> Bool {
        let now = Date().timeIntervalSinceReferenceDate
        var stamps = opStamps[pluginID] ?? []
        stamps.removeAll { now - $0 > 1.0 }
        guard Double(stamps.count) < opsPerSecond else { return false }
        stamps.append(now)
        opStamps[pluginID] = stamps
        return true
    }

    // MARK: Query

    private func roots(pluginID: String, _ obj: [String: JSONValue]) throws -> [UIView] {
        guard let input = obj["handle"], input != .null else { return windows() }
        let handle = handleJSON(obj)
        guard let handle, let view = resolve(handle, pluginID: pluginID) as? UIView else { throw unavailableHandle(handle) }
        return [view]
    }

    private func matches(_ view: UIView, _ match: [String: JSONValue]) -> Bool {
        let className = NSStringFromClass(type(of: view))
        if let name = match["className"]?.stringValue, !Self.classMatches(className, name) { return false }
        if let suffix = match["classSuffix"]?.stringValue, !className.hasSuffix(suffix) { return false }
        if let fragment = match["classContains"]?.stringValue, !className.contains(fragment) { return false }
        if let identifier = match["identifier"]?.stringValue, view.accessibilityIdentifier != identifier { return false }
        if let text = match["text"]?.stringValue, Self.text(of: view) != text { return false }
        if let pattern = match["regex"]?.stringValue {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let text = Self.text(of: view)
            else { return false }
            let range = NSRange(text.startIndex..., in: text)
            guard regex.firstMatch(in: text, range: range) != nil else { return false }
        }
        if let predicate = match["predicate"]?.stringValue {
            let format = NSPredicate(format: predicate)
            guard format.evaluate(with: view) else { return false }
        }
        return true
    }

    /// `className` matches the full runtime name, or the Objective-C-visible
    /// base name when it carries no module: a Swift class is `Luros.ComposerView`
    /// and a plugin should not have to guess the module. `classSuffix` and
    /// `classContains` match a fragment of the full name.
    @objc dynamic static func classMatches(_ actual: String, _ wanted: String) -> Bool {
        if actual == wanted { return true }
        guard !wanted.contains(".") else { return false }
        return actual.split(separator: ".").last.map(String.init) == wanted
    }

    static func text(of view: UIView) -> String? {
        if let label = view as? UILabel { return label.text }
        if let textView = view as? UITextView { return textView.text }
        if let button = view as? UIButton { return button.title(for: .normal) }
        if let field = view as? UITextField { return field.text }
        return nil
    }

    private func query(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        let match = obj["match"]?.objectValue ?? [:]
        let limit = min(Int(exactly: obj["limit"]?.doubleValue ?? 200) ?? 200, 1000)
        var results: [JSONValue] = []
        var stack = try roots(pluginID: pluginID, obj)
        while results.count < limit, let view = stack.popLast() {
            if matches(view, match), canAddress(view, pluginID: pluginID) {
                let handle = register(view, pluginID: pluginID, weak: true)
                results.append(descriptor(view, handle: handle))
            }
            stack.append(contentsOf: view.subviews)
        }
        return .object(["views": .array(results)])
    }

    private func tree(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        let maxDepth = Int(exactly: obj["depth"]?.doubleValue ?? 64) ?? 64
        let includeLayers = obj["layers"]?.boolValue == true
        func walk(_ view: UIView, _ depth: Int) -> JSONValue {
            var node = descriptor(view, handle: nil)
            var fields = node.objectValue ?? [:]
            if includeLayers {
                fields["layer"] = .object(PluginNativeValues.describeLayer(view.layer))
            }
            if depth < maxDepth, !view.subviews.isEmpty {
                fields["children"] = .array(view.subviews.map { walk($0, depth + 1) })
            }
            node = .object(fields)
            return node
        }
        return .object(["windows": .array(try roots(pluginID: pluginID, obj).map { walk($0, 0) })])
    }

    /// Read-only self-check: the layer a handle names (a view's own layer when
    /// the handle is a view) and its sublayers, with the paint properties as
    /// they really are. Without a handle it lists the windows' layers, so a
    /// plugin that lost its handle can still see what is on screen.
    private func layerTree(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        let depth = max(0, min(Int(exactly: obj["depth"]?.doubleValue ?? 8) ?? 8, 64))
        var exception: NSString?
        var result: JSONValue = .null
        func describe(_ node: @escaping () -> JSONValue) throws -> JSONValue {
            PluginNativeExceptionGuard.catching({ result = node(); return NSObject() }, error: &exception)
            if let exception { throw LurosError(.internal, String(exception)) }
            return result
        }
        if obj["handle"] == nil || obj["handle"] == .null {
            return try describe {
                .object(["layers": .array(self.windows().map {
                    self.layerNode($0.layer, pluginID: pluginID, handle: nil, depth: 0, maxDepth: depth)
                })])
            }
        }
        let handle = handleJSON(obj)
        guard let handle, let object = resolve(handle, pluginID: pluginID) else { throw unavailableHandle(handle) }
        guard let layer = (object as? CALayer) ?? (object as? UIView)?.layer else {
            throw LurosError(.badRequest, "Handle \(handle) is neither a layer nor a view")
        }
        return try describe { .object(["layer": self.layerNode(layer, pluginID: pluginID, handle: handle, depth: 0, maxDepth: depth)]) }
    }

    private func layerNode(_ layer: CALayer, pluginID: String, handle: Int64?, depth: Int, maxDepth: Int) -> JSONValue {
        var fields = PluginNativeValues.describeLayer(layer)
        if let handle { fields["handle"] = .number(Double(handle)) }
        if depth < maxDepth, let children = layer.sublayers, !children.isEmpty {
            fields["children"] = .array(children.compactMap { child in
                guard canAddress(child, pluginID: pluginID) else { return nil }
                return layerNode(child, pluginID: pluginID, handle: register(child, pluginID: pluginID, weak: true), depth: depth + 1, maxDepth: maxDepth)
            })
        }
        return .object(fields)
    }

    private func descriptor(_ view: UIView, handle: Int64?) -> JSONValue {
        var obj: [String: JSONValue] = [
            "class": .string(NSStringFromClass(type(of: view))),
            "frame": PluginNativeValues.encode(view.frame),
            "bounds": PluginNativeValues.encode(view.bounds),
            "center": PluginNativeValues.encode(view.center),
            "alpha": .number(Double(view.alpha)),
            "hidden": .bool(view.isHidden),
            "interactive": .bool(view.isUserInteractionEnabled),
            "transform": PluginNativeValues.encode(view.transform),
        ]
        if let handle { obj["handle"] = .number(Double(handle)) }
        if let identifier = view.accessibilityIdentifier { obj["identifier"] = .string(identifier) }
        if let text = Self.text(of: view) { obj["text"] = .string(text) }
        return .object(obj)
    }

    // MARK: Define

    private func create(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let className = obj["class"]?.stringValue else {
            throw LurosError(.badRequest, "Unknown class")
        }
        let shortName = className.split(separator: ".").last.map(String.init) ?? className
        let createdObject: NSObject
        if let custom = createCustomObject?(shortName) ?? createCustomObject?(className) {
            createdObject = custom
        } else {
            guard let cls = Self.resolveClass(className) as? NSObject.Type else {
                throw LurosError(.badRequest, "Unknown class")
            }
            var error: NSString?
            let object = PluginNativeExceptionGuard.catching({
                cls.init()
            }, error: &error)
            if let error { throw LurosError(.internal, String(error)) }
            guard let objInstance = object as? NSObject else {
                throw LurosError(.badRequest, "Class is not instantiable")
            }
            createdObject = objInstance
        }
        let handle = register(createdObject, pluginID: pluginID)
        guard handle >= 0 else { throw LurosError(.unavailable, "Object quota exceeded") }
        if let view = createdObject as? UIView {
            view.isUserInteractionEnabled = obj["interactive"]?.boolValue ?? true
            injected.append((pluginID, view))
        }
        if let layer = createdObject as? CALayer {
            injectedLayers.append((pluginID, layer))
        }
        return .object(["handle": .number(Double(handle))])
    }

    private func restoreProperties(pluginID: String? = nil, only objects: Set<ObjectIdentifier>? = nil) {
        for id in propertyOrder.reversed() {
            guard let edit = propertyEdits[id], pluginID == nil || edit.owner == pluginID,
                  objects == nil || objects?.contains(id.object) == true else { continue }
            propertyEdits[id] = nil
            guard let target = edit.target else { continue }
            var error: NSString?
            PluginNativeExceptionGuard.catching({ edit.undo(target); return NSObject() }, error: &error)
            if let error { onLog?(edit.owner, "warn", "native: could not restore \(id.key): \(error)") }
        }
        propertyOrder.removeAll { propertyEdits[$0] == nil }
    }

    private func propertySnapshot(pluginID: String, target: NSObject, key: String) throws -> (PropertyID, PropertyEdit)? {
        let id = PropertyID(object: ObjectIdentifier(target), key: key)
        if let edit = propertyEdits[id], edit.target != nil {
            guard edit.owner == pluginID else { throw LurosError(.conflict, "Property \(key) is already edited by another plugin") }
            return nil
        }
        if propertyEdits.removeValue(forKey: id) != nil { propertyOrder.removeAll { $0 == id } }
        if let layer = target as? CALayer, let undo = PluginNativeValues.layerUndo(layer, key: key) {
            return (id, PropertyEdit(target: target, owner: pluginID, undo: undo))
        }
        var error: NSString?
        let value = PluginNativeExceptionGuard.catching({ target.value(forKey: key) }, error: &error)
        if let error { throw LurosError(.badRequest, "Cannot snapshot \(key): \(error)") }
        return (id, PropertyEdit(target: target, owner: pluginID) { $0.setValue(value, forKey: key) })
    }

    private func remember(_ snapshot: (PropertyID, PropertyEdit)?) {
        guard let (id, edit) = snapshot else { return }
        propertyEdits[id] = edit
        propertyOrder.append(id)
    }

    private func set(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), var key = obj["key"]?.stringValue else {
            throw LurosError(.badRequest, "Missing handle or key")
        }
        guard let object = resolve(handle, pluginID: pluginID) else {
            throw LurosError(.badRequest, "Handle \(handle) is not live: it was released (remove(…, true) or release) or belongs to another plugin")
        }
        let json = obj["value"] ?? .null
        let hint = obj["hint"]?.stringValue
        // `layer.fillColor` on a view handle means the view's own layer, whose
        // CG-typed properties need the same treatment.
        var target = object
        if key.hasPrefix("layer."), let view = object as? UIView {
            target = view.layer
            key = String(key.dropFirst("layer.".count))
        }
        guard !key.isEmpty, !key.contains("."), !key.hasPrefix("_") else {
            throw LurosError(.badRequest, "Expected a single native property key")
        }
        let snapshot = try propertySnapshot(pluginID: pluginID, target: target, key: key)
        // A layer's CG-typed properties are not object properties: KVC would
        // hand setFillColor: a UIColor and the layer would paint nothing,
        // without raising. Assign those through their real types, inside the
        // exception guard so a raise becomes an error the plugin can read.
        if let layer = target as? CALayer {
            var exception: NSString?
            var problem: String?
            var answer: JSONValue?
            PluginNativeExceptionGuard.catching({
                switch PluginNativeValues.applyLayerValue(layer, key: key, json: json, hint: hint) {
                case .applied(let value): answer = value
                case .unavailable(let reason): problem = reason
                case .notMine: break
                }
                return NSObject()
            }, error: &exception)
            if let exception { throw LurosError(.internal, String(exception)) }
            if let problem { throw LurosError(.badRequest, problem) }
            if let answer {
                remember(snapshot)
                return .object([
                    "ok": .bool(true), "applied": .string("layer"), "value": answer,
                ])
            }
        }
        let value = PluginNativeValues.decode(json, as: hint ?? PluginNativeValues.hint(forKey: key))
        var error: NSString?
        PluginNativeExceptionGuard.catching({
            target.setValue(value, forKey: key)
            return NSObject()
        }, error: &error)
        if let error { throw LurosError(.internal, String(error)) }
        remember(snapshot)
        return .object(["ok": .bool(true), "applied": .string("kvc")])
    }

    private func add(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let parentHandle = handleJSON(obj), let parent = resolve(parentHandle, pluginID: pluginID),
              let childHandle = numberHandle(obj["child"]), let child = resolve(childHandle, pluginID: pluginID)
        else { throw LurosError(.badRequest, "Missing or foreign parent or child handle") }
        guard isInjection(child, pluginID: pluginID), canAddress(parent, pluginID: pluginID) else {
            throw LurosError(.denied, "Only this plugin's injected views or layers may be moved")
        }
        let index = obj["index"]?.doubleValue.flatMap(Int.init(exactly:))
        if let index, index < 0 || index > Int(UInt32.max) { throw LurosError(.badRequest, "Invalid child index") }
        let children: Int
        if let stack = parent as? UIStackView, let view = child as? UIView {
            if let index { stack.insertArrangedSubview(view, at: index) } else { stack.addArrangedSubview(view) }
            children = stack.arrangedSubviews.count
        } else if let view = parent as? UIView, let sub = child as? UIView {
            if let index {
                view.insertSubview(sub, at: index)
            } else {
                view.addSubview(sub)
            }
            children = view.subviews.count
        } else if let layer = parent as? CALayer, let sub = child as? CALayer {
            if let index {
                layer.insertSublayer(sub, at: UInt32(index))
            } else {
                layer.addSublayer(sub)
            }
            children = layer.sublayers?.count ?? 0
        } else if let view = parent as? UIView, let sub = child as? CALayer {
            if let index {
                view.layer.insertSublayer(sub, at: UInt32(index))
            } else {
                view.layer.addSublayer(sub)
            }
            children = view.layer.sublayers?.count ?? 0
        } else {
            throw LurosError(.badRequest, "Unsupported parent/child combination")
        }
        // The count after the add, so a plugin can prove the child landed.
        return .object([
            "ok": .bool(true),
            "children": .number(Double(children)),
            "parentClass": .string(NSStringFromClass(type(of: parent))),
        ])
    }

    private func remove(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle, pluginID: pluginID) else {
            throw LurosError(.badRequest, "Missing handle")
        }
        guard isInjection(object, pluginID: pluginID) else {
            throw LurosError(.denied, "Only this plugin's injected views or layers may be removed")
        }
        if obj["release"]?.boolValue == true {
            let freed = releaseTree(pluginID: pluginID, handle: handle)
            return .object(["ok": .bool(true), "released": .number(Double(freed))])
        }
        if let view = object as? UIView { view.removeFromSuperview() }
        if let layer = object as? CALayer { layer.removeFromSuperlayer() }
        return .object(["ok": .bool(true)])
    }

    /// Detach a subtree and reclaim every handle this plugin owns inside it,
    /// plus observers attached to it, so repeated rebuilds cannot exhaust the
    /// per-plugin object quota.
    @objc dynamic func releaseTree(pluginID: String, handle: Int64) -> Int {
        guard let root = resolve(handle, pluginID: pluginID), isInjection(root, pluginID: pluginID) else { return 0 }
        let ids = subtreeObjects(root)
        let handles = handleOwners.keys.filter { handle in
            guard let object = resolve(handle, pluginID: pluginID) else { return false }
            return ids.contains(ObjectIdentifier(object))
        }
        let freed = handles.filter { created[$0] != nil }.count
        for (id, sub) in subscriptions where sub.pluginID == pluginID {
            guard let handle = sub.handle, handles.contains(handle) else { continue }
            sub.remove()
            subscriptions[id] = nil
        }
        constraints.removeAll { entry in
            guard entry.pluginID == pluginID, handles.contains(entry.handle) else { return false }
            entry.constraint.isActive = false
            return true
        }
        restoreProperties(pluginID: pluginID, only: ids)
        injected.removeAll { $0.pluginID == pluginID && ids.contains(ObjectIdentifier($0.view)) }
        injectedLayers.removeAll { $0.pluginID == pluginID && ids.contains(ObjectIdentifier($0.layer)) }
        for handle in handles { forget(handle, pluginID: pluginID) }
        if let view = root as? UIView { view.removeFromSuperview() }
        if let layer = root as? CALayer { layer.removeFromSuperlayer() }
        return freed
    }

    private func subtreeObjects(_ root: NSObject) -> Set<ObjectIdentifier> {
        var ids: Set<ObjectIdentifier> = []
        var stack: [NSObject] = [root]
        while let object = stack.popLast() {
            ids.insert(ObjectIdentifier(object))
            if let view = object as? UIView {
                stack.append(contentsOf: view.subviews)
                stack.append(view.layer)
            }
            if let layer = object as? CALayer {
                stack.append(contentsOf: layer.sublayers ?? [])
            }
        }
        return ids
    }

    private func constrain(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let view = resolve(handle, pluginID: pluginID) as? UIView,
              let anchorName = obj["anchor"]?.stringValue
        else { throw LurosError(.badRequest, "Missing handle or anchor") }
        let otherView: UIView
        if let input = obj["toHandle"], input != .null {
            let other = numberHandle(input)
            guard let other, let target = resolve(other, pluginID: pluginID) as? UIView else { throw unavailableHandle(other) }
            otherView = target
        } else {
            otherView = view.superview ?? view
        }
        let otherAnchor = obj["toAnchor"]?.stringValue ?? anchorName
        let constant = obj["constant"]?.doubleValue ?? 0
        let constraint: NSLayoutConstraint
        if let lhs = yAxisAnchor(view, anchorName), let rhs = yAxisAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else if let lhs = xAxisAnchor(view, anchorName), let rhs = xAxisAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else if let lhs = dimensionAnchor(view, anchorName), let rhs = dimensionAnchor(otherView, otherAnchor) {
            constraint = lhs.constraint(equalTo: rhs, constant: constant)
        } else {
            throw LurosError(.badRequest, "Unknown or mismatched anchor")
        }
        let snapshot = try propertySnapshot(pluginID: pluginID, target: view, key: "translatesAutoresizingMaskIntoConstraints")
        constraint.priority = UILayoutPriority(Float(obj["priority"]?.doubleValue ?? 1000))
        constraint.isActive = obj["active"]?.boolValue ?? true
        constraints.append((pluginID, handle, constraint))
        view.translatesAutoresizingMaskIntoConstraints = false
        remember(snapshot)
        return .object(["ok": .bool(true)])
    }

    private func yAxisAnchor(_ view: UIView, _ name: String) -> NSLayoutYAxisAnchor? {
        switch name {
        case "top": return view.topAnchor
        case "bottom": return view.bottomAnchor
        case "centerY": return view.centerYAnchor
        default: return nil
        }
    }

    private func xAxisAnchor(_ view: UIView, _ name: String) -> NSLayoutXAxisAnchor? {
        switch name {
        case "leading": return view.leadingAnchor
        case "trailing": return view.trailingAnchor
        case "left": return view.leftAnchor
        case "right": return view.rightAnchor
        case "centerX": return view.centerXAnchor
        default: return nil
        }
    }

    private func dimensionAnchor(_ view: UIView, _ name: String) -> NSLayoutDimension? {
        switch name {
        case "width": return view.widthAnchor
        case "height": return view.heightAnchor
        default: return nil
        }
    }

    private func animate(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle, pluginID: pluginID) else {
            throw LurosError(.badRequest, "Missing handle")
        }
        let layer = (object as? UIView)?.layer ?? (object as? CALayer)
        guard let layer else { throw LurosError(.badRequest, "Not animatable") }
        let duration = obj["duration"]?.doubleValue ?? 0.3
        let keyPath = obj["keyPath"]?.stringValue ?? "opacity"
        let begin = obj["begin"]?.doubleValue ?? 0
        let fillMode = CAMediaTimingFillMode(rawValue: obj["fill"]?.stringValue ?? "both")
        let timingName = obj["timing"]?.stringValue
        let timingFunction = timingName.map { CAMediaTimingFunction(name: CAMediaTimingFunctionName(rawValue: $0)) }
        // An animation on a CG-typed key path needs the CG value too: a UIColor
        // in `toValue` interpolates nothing, exactly as in `set`.
        let hint = obj["hint"]?.stringValue ?? PluginNativeValues.hint(forKey: keyPath)
        func animationValue(_ json: JSONValue) -> Any? {
            let decoded = PluginNativeValues.decode(json, as: hint)
            if let color = decoded as? UIColor { return color.cgColor }
            return decoded
        }
        func configure(_ animation: CAPropertyAnimation) {
            animation.duration = duration
            animation.beginTime = CACurrentMediaTime() + begin
            animation.fillMode = fillMode
            if let timingFunction { animation.timingFunction = timingFunction }
        }
        if obj["values"]?.arrayValue != nil {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = obj["values"]?.arrayValue?.map { animationValue($0) as Any } ?? []
            animation.keyTimes = obj["keyTimes"]?.arrayValue?.compactMap(\.doubleValue).map { NSNumber(value: $0) }
            configure(animation)
            layer.add(animation, forKey: obj["id"]?.stringValue)
        } else {
            let animation = CABasicAnimation(keyPath: keyPath)
            animation.fromValue = animationValue(obj["from"] ?? .null)
            animation.toValue = animationValue(obj["to"] ?? .null)
            animation.autoreverses = obj["autoreverses"]?.boolValue ?? false
            animation.repeatCount = obj["repeat"]?.doubleValue.map(Float.init) ?? 0
            configure(animation)
            layer.add(animation, forKey: obj["id"]?.stringValue)
        }
        return .object(["ok": .bool(true)])
    }

    // MARK: Events

    private func subscribe(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        guard let event = obj["event"]?.stringValue else { throw LurosError(.badRequest, "Missing event") }
        let subID = obj["id"]?.stringValue ?? UUID().uuidString.lowercased()
        let resource = ResourceID(pluginID: pluginID, id: subID)
        guard subscriptions[resource] == nil else { throw LurosError(.conflict, "Subscription ID already in use") }
        let fire: (JSONValue) -> Void = { [weak self] payload in self?.onEvent?(pluginID, subID, payload) }
        let remove: () -> Void
        var targetHandle: Int64?
        switch event {
        case "tap", "pan":
            guard let handle = handleJSON(obj), let view = resolve(handle, pluginID: pluginID) as? UIView else {
                throw LurosError(.badRequest, "Missing handle")
            }
            targetHandle = handle
            let recognizer: UIGestureRecognizer
            if event == "tap" {
                recognizer = UITapGestureRecognizer()
            } else {
                recognizer = UIPanGestureRecognizer()
            }
            let proxy = GestureProxy { gesture in
                var payload: [String: JSONValue] = ["state": .string(Self.stateName(gesture.state))]
                if let pan = gesture as? UIPanGestureRecognizer {
                    let translation = pan.translation(in: view)
                    payload["translation"] = PluginNativeValues.encode(translation)
                }
                fire(.object(payload))
            }
            recognizer.addTarget(proxy, action: #selector(GestureProxy.fire(_:)))
            view.addGestureRecognizer(recognizer)
            remove = {
                _ = proxy
                view.removeGestureRecognizer(recognizer)
            }
        case "valueChanged":
            guard let handle = handleJSON(obj), let control = resolve(handle, pluginID: pluginID) as? UIControl else {
                throw LurosError(.badRequest, "Missing handle")
            }
            targetHandle = handle
            let proxy = ControlValueProxy { sender in
                fire(.object(["value": Self.controlValue(sender)]))
            }
            control.addTarget(proxy, action: #selector(ControlValueProxy.fire(_:)), for: .valueChanged)
            remove = {
                control.removeTarget(proxy, action: #selector(ControlValueProxy.fire(_:)), for: .valueChanged)
            }
        case "kvo":
            guard let handle = handleJSON(obj), let object = resolve(handle, pluginID: pluginID), let keyPath = obj["keyPath"]?.stringValue else {
                throw LurosError(.badRequest, "Missing handle or keyPath")
            }
            targetHandle = handle
            let observer = KVOObserver { change in
                fire(.object(["new": PluginNativeValues.encode(change[.newKey]), "old": PluginNativeValues.encode(change[.oldKey])]))
            }
            object.addObserver(observer, forKeyPath: keyPath, options: [.new, .old], context: nil)
            remove = { object.removeObserver(observer, forKeyPath: keyPath) }
            subscriptions[resource] = Subscription(pluginID: pluginID, handle: targetHandle, remove: remove)
            return .object(["id": .string(subID)])
        case "notification":
            guard let name = obj["name"]?.stringValue else { throw LurosError(.badRequest, "Missing name") }
            let token = NotificationCenter.default.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { note in
                fire(.object(["name": .string(name), "object": PluginNativeValues.encode(note.object)]))
            }
            remove = { NotificationCenter.default.removeObserver(token) }
        case "displayLink":
            let proxy = DisplayLinkProxy { fire(.object(["timestamp": .number(CACurrentMediaTime())])) }
            let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
            link.add(to: .main, forMode: .common)
            remove = { link.invalidate() }
        default:
            throw LurosError(.badRequest, "Unknown event \(event)")
        }
        subscriptions[resource] = Subscription(pluginID: pluginID, handle: targetHandle, remove: remove)
        return .object(["id": .string(subID)])
    }

    private func unsubscribe(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        guard let subID = obj["id"]?.stringValue,
              let sub = subscriptions.removeValue(forKey: ResourceID(pluginID: pluginID, id: subID)) else {
            return .object(["ok": .bool(false)])
        }
        sub.remove()
        return .object(["ok": .bool(true)])
    }

    private static func controlValue(_ sender: UIControl) -> JSONValue {
        switch sender {
        case let slider as UISlider: return .number(Double(slider.value))
        case let toggle as UISwitch: return .bool(toggle.isOn)
        case let stepper as UIStepper: return .number(stepper.value)
        case let segments as UISegmentedControl: return .number(Double(segments.selectedSegmentIndex))
        case let pages as UIPageControl: return .number(Double(pages.currentPage))
        case let picker as UIDatePicker: return .number(picker.date.timeIntervalSince1970)
        case let field as UITextField: return field.text.map(JSONValue.string) ?? .null
        default:
            guard sender.responds(to: NSSelectorFromString("value")) else { return .null }
            var exception: NSString?
            let value = PluginNativeExceptionGuard.catching({ sender.value(forKey: "value") }, error: &exception)
            return exception == nil ? PluginNativeValues.encode(value) : .null
        }
    }

    static func stateName(_ state: UIGestureRecognizer.State) -> String {
        switch state {
        case .began: return "began"
        case .changed: return "changed"
        case .ended: return "ended"
        case .cancelled: return "cancelled"
        case .failed: return "failed"
        default: return "possible"
        }
    }

    // MARK: Reflection & hooks

    private static func resolveClass(_ name: String) -> AnyClass? {
        if let direct = NSClassFromString(name) { return direct }
        if !name.contains("."), let moduleName = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String {
            let sanitized = moduleName.replacingOccurrences(of: " ", with: "_")
            if let prefixed = NSClassFromString("\(sanitized).\(name)") { return prefixed }
        }
        if !name.contains("."), let luros = NSClassFromString("Luros.\(name)") {
            return luros
        }
        return nil
    }

    /// Recursively resolves `{ "$handle": <id> }` placeholders inside invoke
    /// arguments (including inside arrays such as `setRightBarButtonItems:`).
    private func resolveInvokeValue(_ json: JSONValue, hint: String?, pluginID: String) throws -> Any {
        if let dict = json.objectValue, let handleValue = dict["$handle"], let handle = numberHandle(handleValue) {
            guard let object = resolve(handle, pluginID: pluginID) else {
                throw unavailableHandle(handle)
            }
            return object
        }
        if hint == nil, let items = json.arrayValue {
            var resolved: [Any] = []
            resolved.reserveCapacity(items.count)
            for item in items {
                resolved.append(try resolveInvokeValue(item, hint: nil, pluginID: pluginID))
            }
            return resolved as NSArray
        }
        return PluginNativeValues.decode(json, as: hint) ?? NSNull()
    }

    private func controllers(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        let maxDepth = min(max(Int(obj["depth"]?.doubleValue ?? 12), 1), 32)
        func walk(_ vc: UIViewController, _ depth: Int) -> JSONValue {
            var fields: [String: JSONValue] = [
                "handle": .number(Double(register(vc, pluginID: pluginID, weak: true))),
                "class": .string(NSStringFromClass(type(of: vc))),
                "isViewLoaded": .bool(vc.isViewLoaded),
            ]
            if let title = vc.title ?? vc.navigationItem.title, !title.isEmpty {
                fields["title"] = .string(title)
            }
            if vc.isViewLoaded, let v = vc.view {
                fields["viewHandle"] = .number(Double(register(v, pluginID: pluginID, weak: true)))
            }
            fields["navigationItemHandle"] = .number(Double(register(vc.navigationItem, pluginID: pluginID, weak: true)))
            if let nav = vc.navigationController {
                fields["navigationControllerHandle"] = .number(Double(register(nav, pluginID: pluginID, weak: true)))
            }
            if depth < maxDepth {
                let kids = vc.children.map { walk($0, depth + 1) }
                if !kids.isEmpty { fields["children"] = .array(kids) }
                if let presented = vc.presentedViewController {
                    fields["presented"] = walk(presented, depth + 1)
                }
            }
            return .object(fields)
        }
        let roots = windows().compactMap(\.rootViewController).map { walk($0, 0) }
        return .object(["controllers": .array(roots)])
    }

    private func menuItems(pluginID: String, _ obj: [String: JSONValue]) async throws -> JSONValue {
        guard let handle = handleJSON(obj), let object = resolve(handle, pluginID: pluginID) else {
            throw unavailableHandle(handleJSON(obj))
        }
        let rootMenu: UIMenu?
        if let menu = object as? UIMenu {
            rootMenu = menu
        } else if let item = object as? UIBarButtonItem {
            rootMenu = item.menu
        } else if let button = object as? UIButton {
            rootMenu = button.menu
        } else {
            throw LurosError(.badRequest, "Expected UIMenu, UIBarButtonItem or UIButton handle")
        }
        guard let rootMenu else {
            retainedMenuActions[pluginID] = nil
            return .object(["items": .array([])])
        }
        var flattened: [JSONValue] = []
        var collectedActions: [UIKit.UIAction] = []
        await collectMenuElements(
            rootMenu.children,
            pluginID: pluginID,
            into: &flattened,
            retained: &collectedActions,
            depth: 0
        )
        // Strongly retain the latest materialized actions (especially from
        // `UIDeferredMenuElement.uncached`) so their weak handles stay live
        // for the subsequent `invoke(performWithSender:target:)` call.
        retainedMenuActions[pluginID] = collectedActions
        return .object(["items": .array(flattened)])
    }

    private func collectMenuElements(
        _ elements: [UIMenuElement],
        pluginID: String,
        into out: inout [JSONValue],
        retained: inout [UIKit.UIAction],
        depth: Int
    ) async {
        guard depth < 8 else { return }
        for element in elements {
            if let action = element as? UIKit.UIAction {
                retained.append(action)
                var item: [String: JSONValue] = [
                    "title": .string(action.title),
                    "identifier": .string(action.identifier.rawValue),
                    "destructive": .bool(action.attributes.contains(.destructive)),
                    "disabled": .bool(action.attributes.contains(.disabled)),
                    "hidden": .bool(action.attributes.contains(.hidden)),
                    "handle": .number(Double(register(action, pluginID: pluginID, weak: true))),
                ]
                if let subtitle = action.discoverabilityTitle, !subtitle.isEmpty {
                    item["subtitle"] = .string(subtitle)
                }
                out.append(.object(item))
            } else if let submenu = element as? UIMenu {
                await collectMenuElements(submenu.children, pluginID: pluginID, into: &out, retained: &retained, depth: depth + 1)
            } else if let deferred = element as? UIDeferredMenuElement {
                let resolved = await fulfillDeferred(deferred)
                await collectMenuElements(resolved, pluginID: pluginID, into: &out, retained: &retained, depth: depth + 1)
            }
        }
    }

    private func fulfillDeferred(_ element: UIDeferredMenuElement) async -> [UIMenuElement] {
        await withCheckedContinuation { continuation in
            var resumed = false
            let finish: ([UIMenuElement]) -> Void = { items in
                guard !resumed else { return }
                resumed = true
                continuation.resume(returning: items)
            }
            let started = PluginNativeExceptionGuard.fulfillDeferredMenuElement(element) { items in
                DispatchQueue.main.async { finish(items ?? []) }
            }
            if !started {
                finish([])
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
                finish([])
            }
        }
    }

    private func invoke(pluginID: String, _ obj: [String: JSONValue]) throws -> JSONValue {
        let target: AnyObject
        if let handle = handleJSON(obj), let object = resolve(handle, pluginID: pluginID) {
            target = object
        } else if let className = obj["class"]?.stringValue, let cls = Self.resolveClass(className) {
            target = cls
        } else {
            throw LurosError(.badRequest, "Missing handle or class")
        }
        guard let selectorName = obj["selector"]?.stringValue else { throw LurosError(.badRequest, "Missing selector") }
        let selector = NSSelectorFromString(selectorName)
        let args = obj["args"]?.arrayValue ?? []
        let argHints = obj["argHints"]?.arrayValue
        let defaultHint = obj["hint"]?.stringValue
        var resolvedArgs: [Any] = []
        resolvedArgs.reserveCapacity(args.count)
        for (index, arg) in args.enumerated() {
            let argHint = argHints.flatMap { index < $0.count ? $0[index].stringValue : nil } ?? defaultHint
            resolvedArgs.append(try resolveInvokeValue(arg, hint: argHint, pluginID: pluginID))
        }
        var hasReturn: ObjCBool = false
        var error: NSString?
        let result = PluginNativeExceptionGuard.invokeTarget(
            target,
            selector: selector,
            arguments: resolvedArgs,
            hasReturnValue: &hasReturn,
            error: &error
        )
        if let error {
            let msg = String(error)
            if msg.hasPrefix("Does not respond to ") {
                throw LurosError(.badRequest, msg)
            }
            throw LurosError(.internal, msg)
        }
        var response: [String: JSONValue] = [
            "result": hasReturn.boolValue ? PluginNativeValues.encode(result) : .null,
        ]
        if hasReturn.boolValue, let object = result as? NSObject {
            let handle = register(object, pluginID: pluginID, weak: true)
            if handle >= 0 { response["handle"] = .number(Double(handle)) }
            if let array = object as? [NSObject] {
                let handles = array.compactMap { item -> JSONValue? in
                    let h = register(item, pluginID: pluginID, weak: true)
                    return h >= 0 ? .number(Double(h)) : nil
                }
                if !handles.isEmpty { response["handles"] = .array(handles) }
            }
        }
        return .object(response)
    }

    private func hook(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        let hookID = obj["id"]?.stringValue ?? UUID().uuidString.lowercased()
        let message = PluginNativeSwizzle.shared.hook(
            pluginID: pluginID,
            hookID: hookID,
            className: obj["class"]?.stringValue ?? "",
            selectorName: obj["selector"]?.stringValue ?? "",
            mode: obj["mode"]?.stringValue ?? "after",
            signature: obj["signature"]?.stringValue ?? "",
            isClassMethod: obj["classMethod"]?.boolValue ?? false
        )
        if let message { return .object(["error": .string(message)]) }
        return .object(["id": .string(hookID)])
    }

    private func unhook(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        guard let hookID = obj["id"]?.stringValue else { return .object(["ok": .bool(false)]) }
        return .object(["ok": .bool(PluginNativeSwizzle.shared.unhook(pluginID: pluginID, hookID: hookID))])
    }

    private func release(pluginID: String, _ obj: [String: JSONValue]) -> JSONValue {
        guard let handle = handleJSON(obj), handleOwners[handle] == pluginID else { return .object(["ok": .bool(false)]) }
        forget(handle, pluginID: pluginID)
        return .object(["ok": .bool(true)])
    }
}

/// Gesture target that forwards recognizer callbacks to a closure. Retained by
/// the subscription's remove closure (recognizers do not retain their target).
private final class GestureProxy: NSObject {
    private let handler: (UIGestureRecognizer) -> Void
    init(handler: @escaping (UIGestureRecognizer) -> Void) { self.handler = handler }
    @objc func fire(_ gesture: UIGestureRecognizer) { handler(gesture) }
}

/// Target for UIControl events: receives the sender, not a UIAction object.
private final class ControlValueProxy: NSObject {
    private let handler: (UIControl) -> Void
    init(handler: @escaping (UIControl) -> Void) { self.handler = handler }
    @objc func fire(_ control: UIControl) { handler(control) }
}

/// KVO bridge that forwards changes to a closure.
private final class KVOObserver: NSObject {
    private let handler: ([NSKeyValueChangeKey: Any]) -> Void
    init(handler: @escaping ([NSKeyValueChangeKey: Any]) -> Void) { self.handler = handler }
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        handler(change ?? [:])
    }
}

/// CADisplayLink target that forwards ticks to a closure.
private final class DisplayLinkProxy: NSObject {
    private let handler: () -> Void
    init(handler: @escaping () -> Void) { self.handler = handler }
    @objc func tick() { handler() }
}
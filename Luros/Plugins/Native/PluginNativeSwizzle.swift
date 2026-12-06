import LurosCore
import ObjectiveC.runtime
import UIKit

/// Restorable method-swizzle registry for plugin hooks. One active hook per
/// (class, selector); a second hook on the same pair is refused until the first
/// is restored, so rollback is always a single `method_setImplementation` back
/// to the saved IMP. before/after call the original; replace suppresses it and
/// only fires the event (JS cannot return a value synchronously).
@MainActor
final class PluginNativeSwizzle {
    static let shared = PluginNativeSwizzle()

    /// Set by the executor: (pluginID, hookID, target instance, argument descriptors).
    var onFire: ((String, String, NSObject?, [JSONValue]) -> Void)?

    struct Entry {
        let pluginID: String
        let hookID: String
        let cls: AnyClass
        let selector: Selector
        let previousIMP: IMP
        let mode: String
    }

    private var entries: [Entry] = []
    private var activeKeys: [String: String] = [:]

    @objc dynamic var pluginIDs: Set<String> { Set(entries.map(\.pluginID)) }

    private init() {}

    private func key(_ cls: AnyClass, _ selector: Selector) -> String {
        "\(NSStringFromClass(cls))#\(NSStringFromSelector(selector))"
    }

    @objc dynamic func hook(
        pluginID: String,
        hookID: String,
        className: String,
        selectorName: String,
        mode: String,
        signature: String,
        isClassMethod: Bool = false
    ) -> String? {
        guard let baseCls = Self.resolveClass(className) else { return "Unknown class \(className)" }
        let cls: AnyClass
        if isClassMethod {
            guard let meta = object_getClass(baseCls) else { return "No metaclass for \(className)" }
            cls = meta
        } else {
            cls = baseCls
        }
        let selector = NSSelectorFromString(selectorName)
        guard let method = class_getInstanceMethod(cls, selector) else { return "Unknown method \(selectorName)" }
        let resolvedSignature = signature.isEmpty ? (Self.inferSignature(method) ?? "") : signature
        guard ["before", "after", "replace"].contains(mode) else { return "Unsupported hook mode \(mode)" }
        guard Self.matches(method, signature: resolvedSignature) else {
            return "Method does not match requested signature \(resolvedSignature)"
        }
        guard !entries.contains(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else {
            return "Hook ID is already in use"
        }
        let pairKey = key(cls, selector)
        if activeKeys[pairKey] != nil { return "Already hooked by another plugin" }
        let previousIMP = method_getImplementation(method)
        let fire: (AnyObject?, [JSONValue]) -> Void = { [weak self] target, args in
            self?.onFire?(pluginID, hookID, target as? NSObject, args)
        }
        // A block IMP receives self and the method's explicit arguments, never _cmd.
        // The saved IMP, in contrast, needs the actual selector as its second argument.
        let newIMP: IMP
        switch resolvedSignature {
        case "v":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject) in
                if mode == "before" { fire(obj, []) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> Void).self)(obj, selector)
                }
                if mode != "before" { fire(obj, []) }
            } as @convention(block) (AnyObject) -> Void)
        case "o":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject) -> AnyObject? in
                if mode == "before" { fire(obj, []) }
                let result = mode == "replace" ? nil : unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector) -> AnyObject?).self)(obj, selector)
                if mode != "before" { fire(obj, []) }
                return result
            } as @convention(block) (AnyObject) -> AnyObject?)
        case "vo":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, arg: AnyObject?) in
                if mode == "before" { fire(obj, [PluginNativeValues.encode(arg)]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> Void).self)(obj, selector, arg)
                }
                if mode != "before" { fire(obj, [PluginNativeValues.encode(arg)]) }
            } as @convention(block) (AnyObject, AnyObject?) -> Void)
        case "vB":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, flag: ObjCBool) in
                if mode == "before" { fire(obj, [.bool(flag.boolValue)]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, ObjCBool) -> Void).self)(obj, selector, flag)
                }
                if mode != "before" { fire(obj, [.bool(flag.boolValue)]) }
            } as @convention(block) (AnyObject, ObjCBool) -> Void)
        case "voB":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, arg: AnyObject?, flag: ObjCBool) in
                if mode == "before" { fire(obj, [PluginNativeValues.encode(arg), .bool(flag.boolValue)]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?, ObjCBool) -> Void).self)(obj, selector, arg, flag)
                }
                if mode != "before" { fire(obj, [PluginNativeValues.encode(arg), .bool(flag.boolValue)]) }
            } as @convention(block) (AnyObject, AnyObject?, ObjCBool) -> Void)
        case "voo":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, arg1: AnyObject?, arg2: AnyObject?) in
                if mode == "before" { fire(obj, [PluginNativeValues.encode(arg1), PluginNativeValues.encode(arg2)]) }
                if mode != "replace" {
                    unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> Void).self)(obj, selector, arg1, arg2)
                }
                if mode != "before" { fire(obj, [PluginNativeValues.encode(arg1), PluginNativeValues.encode(arg2)]) }
            } as @convention(block) (AnyObject, AnyObject?, AnyObject?) -> Void)
        case "oo":
            newIMP = imp_implementationWithBlock({ (obj: AnyObject, arg: AnyObject?) -> AnyObject? in
                if mode == "before" { fire(obj, [PluginNativeValues.encode(arg)]) }
                let result = mode == "replace" ? nil : unsafeBitCast(previousIMP, to: (@convention(c) (AnyObject, Selector, AnyObject?) -> AnyObject?).self)(obj, selector, arg)
                if mode != "before" { fire(obj, [PluginNativeValues.encode(arg)]) }
                return result
            } as @convention(block) (AnyObject, AnyObject?) -> AnyObject?)
        default:
            return "Unsupported signature \(resolvedSignature); use v, o, vo, vB, voB, voo or oo"
        }
        // If `cls` inherits `method` from a superclass, add a local override on
        // `cls` so only `cls` (and its subclasses) are hooked; restoring sets
        // the override back to `previousIMP`.
        if let superclass = class_getSuperclass(cls), class_getInstanceMethod(superclass, selector) == method {
            let types = method_getTypeEncoding(method)
            if !class_addMethod(cls, selector, newIMP, types) {
                method_setImplementation(method, newIMP)
            }
        } else {
            method_setImplementation(method, newIMP)
        }
        entries.append(Entry(pluginID: pluginID, hookID: hookID, cls: cls, selector: selector, previousIMP: previousIMP, mode: mode))
        activeKeys[pairKey] = hookID
        return nil
    }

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

    private static func encoding(_ value: UnsafeMutablePointer<CChar>?) -> String {
        guard let value else { return "" }
        defer { free(value) }
        return String(cString: value)
    }

    private static func isObjectType(_ type: String) -> Bool {
        type == "@" || type.hasPrefix("@\"") || type == "#"
    }

    private static func isBoolType(_ type: String) -> Bool {
        type == "B" || type == "c"
    }

    private static func inferSignature(_ method: Method) -> String? {
        let result = encoding(method_copyReturnType(method))
        let argc = method_getNumberOfArguments(method)
        switch argc {
        case 2:
            if result == "v" { return "v" }
            if isObjectType(result) { return "o" }
        case 3:
            let a0 = encoding(method_copyArgumentType(method, 2))
            if result == "v", isObjectType(a0) { return "vo" }
            if result == "v", isBoolType(a0) { return "vB" }
            if isObjectType(result), isObjectType(a0) { return "oo" }
        case 4:
            let a0 = encoding(method_copyArgumentType(method, 2))
            let a1 = encoding(method_copyArgumentType(method, 3))
            if result == "v", isObjectType(a0), isBoolType(a1) { return "voB" }
            if result == "v", isObjectType(a0), isObjectType(a1) { return "voo" }
        default:
            break
        }
        return nil
    }

    private static func matches(_ method: Method, signature: String) -> Bool {
        let result = encoding(method_copyReturnType(method))
        let argc = method_getNumberOfArguments(method)
        switch signature {
        case "v": return argc == 2 && result == "v"
        case "o": return argc == 2 && isObjectType(result)
        case "vo": return argc == 3 && result == "v" && isObjectType(encoding(method_copyArgumentType(method, 2)))
        case "vB": return argc == 3 && result == "v" && isBoolType(encoding(method_copyArgumentType(method, 2)))
        case "voB":
            return argc == 4 && result == "v"
                && isObjectType(encoding(method_copyArgumentType(method, 2)))
                && isBoolType(encoding(method_copyArgumentType(method, 3)))
        case "voo":
            return argc == 4 && result == "v"
                && isObjectType(encoding(method_copyArgumentType(method, 2)))
                && isObjectType(encoding(method_copyArgumentType(method, 3)))
        case "oo":
            return argc == 3 && isObjectType(result)
                && isObjectType(encoding(method_copyArgumentType(method, 2)))
        default: return false
        }
    }

    @objc dynamic func unhook(pluginID: String, hookID: String) -> Bool {
        guard let index = entries.firstIndex(where: { $0.pluginID == pluginID && $0.hookID == hookID }) else { return false }
        restore(at: index)
        return true
    }

    @objc dynamic func restore(pluginID: String) {
        for index in entries.indices.reversed() where entries[index].pluginID == pluginID {
            restore(at: index)
        }
    }

    @objc dynamic func restoreAll() {
        for index in entries.indices.reversed() { restore(at: index) }
    }

    private func restore(at index: Int) {
        let entry = entries[index]
        if let method = class_getInstanceMethod(entry.cls, entry.selector) {
            method_setImplementation(method, entry.previousIMP)
        }
        activeKeys[key(entry.cls, entry.selector)] = nil
        entries.remove(at: index)
    }
}
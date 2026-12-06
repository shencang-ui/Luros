import LurosCore
import UIKit

/// JSON ↔ UIKit / CoreGraphics codec for the plugin native executor. Plugins
/// describe colors, fonts, geometry and paths as plain JSON; the executor
/// turns them into real values and turns live objects back into descriptors.
enum PluginNativeValues {
    // MARK: Encode

    static func encode(_ value: Any?) -> JSONValue {
        guard let value, !(value is NSNull) else { return .null }
        if let bool = value as? Bool { return .bool(bool) }
        if let number = value as? NSNumber { return .number(number.doubleValue) }
        if let string = value as? String { return .string(string) }
        if let color = value as? UIColor { return encodeColor(color) }
        if let font = value as? UIFont { return encodeFont(font) }
        if let point = value as? CGPoint { return .object(["x": .number(point.x), "y": .number(point.y)]) }
        if let size = value as? CGSize { return .object(["w": .number(size.width), "h": .number(size.height)]) }
        if let rect = value as? CGRect {
            return .object([
                "x": .number(rect.origin.x), "y": .number(rect.origin.y),
                "w": .number(rect.size.width), "h": .number(rect.size.height),
            ])
        }
        if let transform = value as? CGAffineTransform {
            return .object([
                "a": .number(transform.a), "b": .number(transform.b),
                "c": .number(transform.c), "d": .number(transform.d),
                "tx": .number(transform.tx), "ty": .number(transform.ty),
            ])
        }
        if let insets = value as? UIEdgeInsets {
            return .object([
                "top": .number(insets.top), "left": .number(insets.left),
                "bottom": .number(insets.bottom), "right": .number(insets.right),
            ])
        }
        if let array = value as? [Any] { return .array(array.map(encode)) }
        if let dict = value as? [String: Any] {
            return .object(dict.mapValues(encode))
        }
        if let object = value as? NSObject {
            return .object(["class": .string(NSStringFromClass(type(of: object)))])
        }
        return .null
    }

    static func encodeColor(_ color: UIColor) -> JSONValue {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        guard color.getRed(&red, green: &green, blue: &blue, alpha: &alpha) else {
            return .string("label")
        }
        return .object([
            "r": .number(Double(red)), "g": .number(Double(green)),
            "b": .number(Double(blue)), "a": .number(Double(alpha)),
        ])
    }

    static func encodeFont(_ font: UIFont) -> JSONValue {
        .object(["name": .string(font.fontName), "size": .number(Double(font.pointSize))])
    }

    // MARK: Decode

    static func decode(_ json: JSONValue, as hint: String?) -> Any? {
        switch hint {
        case "color": return decodeColor(json)
        case "font": return decodeFont(json)
        case "point": return decodePoint(json)
        case "size": return decodeSize(json)
        case "rect": return decodeRect(json)
        case "transform": return decodeTransform(json)
        case "insets", "edgeInsets": return decodeInsets(json)
        case "path": return decodePath(json)
        case "url": return json.stringValue.flatMap { URL(string: $0) } as NSURL?
        case "indexPath":
            if let obj = json.objectValue,
               let row = obj["row"]?.doubleValue,
               let section = obj["section"]?.doubleValue
            {
                return NSIndexPath(row: Int(row), section: Int(section))
            }
            return nil
        default: return decodeBasic(json)
        }
    }

    static func decodeBasic(_ json: JSONValue) -> Any? {
        switch json {
        case .null: return nil
        case .bool(let value): return value
        case .number(let value): return NSNumber(value: value)
        case .string(let value): return value
        case .array(let values): return values.map(decodeBasic)
        case .object(let values): return values.mapValues(decodeBasic)
        }
    }

    static func decodeColor(_ json: JSONValue) -> UIColor? {
        if let name = json.stringValue { return semanticColor(name) ?? hexColor(name) }
        guard let obj = json.objectValue else { return nil }
        if let name = obj["name"]?.stringValue, let color = semanticColor(name) { return color }
        let red = obj["r"]?.doubleValue ?? 0
        let green = obj["g"]?.doubleValue ?? 0
        let blue = obj["b"]?.doubleValue ?? 0
        let alpha = obj["a"]?.doubleValue ?? 1
        return UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }

    static func semanticColor(_ name: String) -> UIColor? {
        switch name {
        case "label": return .label
        case "secondaryLabel": return .secondaryLabel
        case "tertiaryLabel": return .tertiaryLabel
        case "quaternaryLabel": return .quaternaryLabel
        case "systemBackground": return .systemBackground
        case "secondarySystemBackground": return .secondarySystemBackground
        case "tertiarySystemBackground": return .tertiarySystemBackground
        case "systemGroupedBackground": return .systemGroupedBackground
        case "separator": return .separator
        case "opaqueSeparator": return .opaqueSeparator
        case "link": return .link
        case "systemRed": return .systemRed
        case "systemGreen": return .systemGreen
        case "systemBlue": return .systemBlue
        case "systemOrange": return .systemOrange
        case "systemYellow": return .systemYellow
        case "systemPink": return .systemPink
        case "systemPurple": return .systemPurple
        case "systemTeal": return .systemTeal
        case "systemIndigo": return .systemIndigo
        case "systemMint": return .systemMint
        case "systemCyan": return .systemCyan
        case "systemBrown": return .systemBrown
        case "systemGray": return .systemGray
        case "systemGray2": return .systemGray2
        case "systemGray3": return .systemGray3
        case "systemGray4": return .systemGray4
        case "systemGray5": return .systemGray5
        case "systemGray6": return .systemGray6
        case "clear": return .clear
        case "black": return .black
        case "white": return .white
        default: return nil
        }
    }

    static func hexColor(_ text: String) -> UIColor? {
        var hex = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if hex.hasPrefix("#") { hex.removeFirst() }
        guard hex.count == 6 || hex.count == 8, let value = UInt64(hex, radix: 16) else { return nil }
        if hex.count == 6 {
            return UIColor(
                red: CGFloat((value >> 16) & 0xff) / 255,
                green: CGFloat((value >> 8) & 0xff) / 255,
                blue: CGFloat(value & 0xff) / 255,
                alpha: 1
            )
        }
        return UIColor(
            red: CGFloat((value >> 24) & 0xff) / 255,
            green: CGFloat((value >> 16) & 0xff) / 255,
            blue: CGFloat((value >> 8) & 0xff) / 255,
            alpha: CGFloat(value & 0xff) / 255
        )
    }

    static func decodeFont(_ json: JSONValue) -> UIFont? {
        guard let obj = json.objectValue else { return nil }
        let size = obj["size"]?.doubleValue ?? Double(UIFont.preferredFont(forTextStyle: .body).pointSize)
        let weight = fontWeight(obj["weight"]?.stringValue)
        if obj["monospaced"]?.boolValue == true {
            return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        }
        if let name = obj["name"]?.stringValue, let font = UIFont(name: name, size: size) { return font }
        return UIFont.systemFont(ofSize: size, weight: weight)
    }

    static func fontWeight(_ name: String?) -> UIFont.Weight {
        switch name {
        case "ultraLight": return .ultraLight
        case "thin": return .thin
        case "light": return .light
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        case "heavy": return .heavy
        case "black": return .black
        default: return .regular
        }
    }

    static func decodePoint(_ json: JSONValue) -> CGPoint? {
        guard let obj = json.objectValue else { return nil }
        return CGPoint(x: obj["x"]?.doubleValue ?? 0, y: obj["y"]?.doubleValue ?? 0)
    }

    static func decodeSize(_ json: JSONValue) -> CGSize? {
        guard let obj = json.objectValue else { return nil }
        return CGSize(width: obj["w"]?.doubleValue ?? 0, height: obj["h"]?.doubleValue ?? 0)
    }

    static func decodeRect(_ json: JSONValue) -> CGRect? {
        guard let obj = json.objectValue else { return nil }
        return CGRect(
            x: obj["x"]?.doubleValue ?? 0, y: obj["y"]?.doubleValue ?? 0,
            width: obj["w"]?.doubleValue ?? 0, height: obj["h"]?.doubleValue ?? 0
        )
    }

    static func decodeTransform(_ json: JSONValue) -> CGAffineTransform? {
        guard let obj = json.objectValue else { return nil }
        if let angle = obj["rotation"]?.doubleValue { return CGAffineTransform(rotationAngle: angle) }
        if let scale = obj["scale"]?.doubleValue { return CGAffineTransform(scaleX: scale, y: scale) }
        return CGAffineTransform(
            a: obj["a"]?.doubleValue ?? 1, b: obj["b"]?.doubleValue ?? 0,
            c: obj["c"]?.doubleValue ?? 0, d: obj["d"]?.doubleValue ?? 1,
            tx: obj["tx"]?.doubleValue ?? 0, ty: obj["ty"]?.doubleValue ?? 0
        )
    }

    static func decodeInsets(_ json: JSONValue) -> UIEdgeInsets? {
        guard let obj = json.objectValue else { return nil }
        return UIEdgeInsets(
            top: obj["top"]?.doubleValue ?? 0, left: obj["left"]?.doubleValue ?? 0,
            bottom: obj["bottom"]?.doubleValue ?? 0, right: obj["right"]?.doubleValue ?? 0
        )
    }

    /// A path as an ordered command list: `moveTo`, `lineTo`, `curveTo`
    /// (two control points + end), `quadTo`, `close`. Enough for vines, rings
    /// and arbitrary shapes without shipping an SVG parser.
    static func decodePath(_ json: JSONValue) -> CGPath? {
        guard let commands = json.objectValue?["commands"]?.arrayValue else { return nil }
        let path = UIBezierPath()
        for command in commands {
            guard let obj = command.objectValue, let op = obj["op"]?.stringValue else { continue }
            let args = obj["args"]?.arrayValue?.compactMap(\.doubleValue) ?? []
            switch op {
            case "moveTo" where args.count >= 2:
                path.move(to: CGPoint(x: args[0], y: args[1]))
            case "lineTo" where args.count >= 2:
                path.addLine(to: CGPoint(x: args[0], y: args[1]))
            case "curveTo", "cubicTo":
                guard args.count >= 6 else { continue }
                path.addCurve(
                    to: CGPoint(x: args[4], y: args[5]),
                    controlPoint1: CGPoint(x: args[0], y: args[1]),
                    controlPoint2: CGPoint(x: args[2], y: args[3])
                )
            case "quadTo" where args.count >= 4:
                path.addQuadCurve(
                    to: CGPoint(x: args[2], y: args[3]),
                    controlPoint: CGPoint(x: args[0], y: args[1])
                )
            case "close":
                path.close()
            default:
                continue
            }
        }
        return path.cgPath
    }

    /// CALayer.transform is a CATransform3D, not the CGAffineTransform a UIView
    /// holds. Accept the same 2-D description (`a`, `b`, `c`, `d`, `tx`, `ty`,
    /// or `rotation` / `scale`) and the full 4×4 matrix.
    static func decodeTransform3D(_ json: JSONValue) -> CATransform3D {
        guard let obj = json.objectValue else { return CATransform3DIdentity }
        if let m11 = obj["m11"]?.doubleValue {
            func m(_ name: String, _ fallback: Double) -> CGFloat { CGFloat(obj[name]?.doubleValue ?? fallback) }
            return CATransform3D(
                m11: CGFloat(m11), m12: m("m12", 0), m13: m("m13", 0), m14: m("m14", 0),
                m21: m("m21", 0), m22: m("m22", 1), m23: m("m23", 0), m24: m("m24", 0),
                m31: m("m31", 0), m32: m("m32", 0), m33: m("m33", 1), m34: m("m34", 0),
                m41: m("m41", 0), m42: m("m42", 0), m43: m("m43", 0), m44: m("m44", 1)
            )
        }
        return CATransform3DMakeAffineTransform(decodeTransform(json) ?? .identity)
    }

    // MARK: CoreGraphics-typed properties

    /// The codec a property name implies, so `set(handle, "fillColor", "#f00")`
    /// works without spelling the hint. An explicit hint always wins.
    static func hint(forKey key: String) -> String? {
        if key == "color" || key == "colors" || key.hasSuffix("Color") { return "color" }
        switch key {
        case "path", "shadowPath": return "path"
        case "frame", "bounds", "contentsRect", "contentsCenter": return "rect"
        case "position", "anchorPoint", "center": return "point"
        case "size", "shadowOffset": return "size"
        case "transform", "sublayerTransform": return "transform"
        case "font": return "font"
        case "layoutMargins", "directionalLayoutMargins", "edgeInsets": return "insets"
        default: return nil
        }
    }

    /// What a CG-typed key did to a layer.
    enum LayerValueResult {
        /// The layer holds the value: what `readLayerValue` answers now.
        case applied(JSONValue)
        /// Not a key of this kind: the caller carries on with KVC.
        case notMine
        /// The key names a property this layer's class does not have — a clear
        /// refusal instead of a KVC exception nobody can read.
        case unavailable(String)
    }

    /// Assign the layer properties whose type KVC cannot carry. `fillColor`,
    /// `strokeColor`, `backgroundColor`, `borderColor` and `shadowColor` are
    /// `CGColorRef`, `path` and `shadowPath` are `CGPathRef`, and `transform` is
    /// a `CATransform3D`; the codec produces UIColor, CGPath and CGAffineTransform.
    /// Handing a UIColor to `setFillColor:` raises nothing and paints nothing —
    /// measured on device: 0 pixels through KVC, 2740 through the typed setter.
    static func applyLayerValue(_ layer: CALayer, key: String, json: JSONValue, hint: String?) -> LayerValueResult {
        let hint = hint ?? self.hint(forKey: key)
        switch key {
        case "colors":
            guard hint == "color" else { return .notMine }
            guard let gradient = layer as? CAGradientLayer else {
                return .unavailable("colors is a CAGradientLayer property; this handle is \(NSStringFromClass(type(of: layer)))")
            }
            gradient.colors = (json.arrayValue ?? []).map { decodeColor($0)?.cgColor as Any }
            return .applied(readLayerValue(layer, key: key))
        case "path":
            guard hint == "path" else { return .notMine }
            guard let shape = layer as? CAShapeLayer else {
                return .unavailable("path is a CAShapeLayer property; this handle is \(NSStringFromClass(type(of: layer)))")
            }
            shape.path = decodePath(json)
            return .applied(readLayerValue(layer, key: key))
        case "shadowPath":
            guard hint == "path" else { return .notMine }
            layer.shadowPath = decodePath(json)
            return .applied(readLayerValue(layer, key: key))
        case "transform", "sublayerTransform":
            guard hint == "transform" || hint == "transform3d" else { return .notMine }
            layer.setValue(NSValue(caTransform3D: decodeTransform3D(json)), forKey: key)
            return .applied(readLayerValue(layer, key: key))
        default:
            break
        }
        guard hint == "color", key == "color" || key.hasSuffix("Color") else { return .notMine }
        let color = decodeColor(json)
        switch key {
        case "backgroundColor": layer.backgroundColor = color?.cgColor
        case "borderColor": layer.borderColor = color?.cgColor
        case "shadowColor": layer.shadowColor = color?.cgColor
        case "fillColor":
            guard let shape = layer as? CAShapeLayer else {
                return .unavailable("fillColor is a CAShapeLayer property; this handle is \(NSStringFromClass(type(of: layer)))")
            }
            shape.fillColor = color?.cgColor
        case "strokeColor":
            guard let shape = layer as? CAShapeLayer else {
                return .unavailable("strokeColor is a CAShapeLayer property; this handle is \(NSStringFromClass(type(of: layer)))")
            }
            shape.strokeColor = color?.cgColor
        case "foregroundColor":
            guard let text = layer as? CATextLayer else {
                return .unavailable("foregroundColor is a CATextLayer property; this handle is \(NSStringFromClass(type(of: layer)))")
            }
            text.foregroundColor = color?.cgColor
        default:
            // Another layer subclass with a CGColor property (CAEmitterCell, a
            // custom layer): KVC with the reference itself, never the UIColor.
            guard let color else { return .notMine }
            layer.setValue(cfObject(color.cgColor), forKey: key)
        }
        return .applied(readLayerValue(layer, key: key))
    }

    /// Keep native values, rather than descriptive JSON (a path description
    /// cannot reconstruct the path and a color description can lose its space).
    static func layerUndo(_ layer: CALayer, key: String) -> ((NSObject) -> Void)? {
        func snapshot<T: CALayer, Value>(_ object: T, _ property: ReferenceWritableKeyPath<T, Value>) -> (NSObject) -> Void {
            let original = object[keyPath: property]
            return { ($0 as? T)?[keyPath: property] = original }
        }
        switch key {
        case "colors": return (layer as? CAGradientLayer).map { snapshot($0, \.colors) }
        case "path": return (layer as? CAShapeLayer).map { snapshot($0, \.path) }
        case "fillColor": return (layer as? CAShapeLayer).map { snapshot($0, \.fillColor) }
        case "strokeColor": return (layer as? CAShapeLayer).map { snapshot($0, \.strokeColor) }
        case "foregroundColor": return (layer as? CATextLayer).map { snapshot($0, \.foregroundColor) }
        case "shadowPath": return snapshot(layer, \.shadowPath)
        case "backgroundColor": return snapshot(layer, \.backgroundColor)
        case "borderColor": return snapshot(layer, \.borderColor)
        case "shadowColor": return snapshot(layer, \.shadowColor)
        case "transform": return snapshot(layer, \.transform)
        case "sublayerTransform": return snapshot(layer, \.sublayerTransform)
        default: return nil
        }
    }

    /// What a CG-typed property holds after `applyLayerValue`, so `set` can
    /// answer with the value the layer really took.
    static func readLayerValue(_ layer: CALayer, key: String) -> JSONValue {
        switch key {
        case "colors":
            guard let gradient = layer as? CAGradientLayer else { return .null }
            return .array(((gradient.colors as? [CGColor]) ?? []).map(encodeCGColor))
        case "path":
            return describePath((layer as? CAShapeLayer)?.path)
        case "shadowPath":
            return describePath(layer.shadowPath)
        case "transform":
            return encodeTransform3D(layer.transform)
        case "sublayerTransform":
            return encodeTransform3D(layer.sublayerTransform)
        case "backgroundColor":
            return encodeCGColor(layer.backgroundColor)
        case "borderColor":
            return encodeCGColor(layer.borderColor)
        case "shadowColor":
            return encodeCGColor(layer.shadowColor)
        case "fillColor":
            return encodeCGColor((layer as? CAShapeLayer)?.fillColor)
        case "strokeColor":
            return encodeCGColor((layer as? CAShapeLayer)?.strokeColor)
        case "foregroundColor":
            return encodeCGColor((layer as? CATextLayer)?.foregroundColor)
        default:
            return .null
        }
    }

    /// A CF reference as an object pointer, which KVC passes to the setter
    /// unchanged. CGColor is not an NSObject: handing it over as `Any` would
    /// box it in a Swift value the setter cannot read.
    static func cfObject(_ color: CGColor) -> NSObject {
        unsafeBitCast(color, to: NSObject.self)
    }

    // MARK: Layer description

    /// One layer, flat: geometry, the CG-typed paint properties and the
    /// subclass extras. The executor adds handles and recurses into sublayers.
    static func describeLayer(_ layer: CALayer) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "class": .string(NSStringFromClass(type(of: layer))),
            "frame": encode(layer.frame),
            "bounds": encode(layer.bounds),
            "position": encode(layer.position),
            "anchorPoint": encode(layer.anchorPoint),
            "zPosition": .number(Double(layer.zPosition)),
            "opacity": .number(Double(layer.opacity)),
            "hidden": .bool(layer.isHidden),
            "masksToBounds": .bool(layer.masksToBounds),
            "cornerRadius": .number(Double(layer.cornerRadius)),
            "borderWidth": .number(Double(layer.borderWidth)),
            "backgroundColor": encodeCGColor(layer.backgroundColor),
            "borderColor": encodeCGColor(layer.borderColor),
            "shadowColor": encodeCGColor(layer.shadowColor),
            "shadowOpacity": .number(Double(layer.shadowOpacity)),
            "shadowRadius": .number(Double(layer.shadowRadius)),
            "shadowOffset": encode(layer.shadowOffset),
            "shadowPath": describePath(layer.shadowPath),
            "sublayers": .number(Double(layer.sublayers?.count ?? 0)),
            "superlayer": layer.superlayer.map { .string(NSStringFromClass(type(of: $0))) } ?? .null,
        ]
        if let shape = layer as? CAShapeLayer {
            obj["fillColor"] = encodeCGColor(shape.fillColor)
            obj["strokeColor"] = encodeCGColor(shape.strokeColor)
            obj["path"] = describePath(shape.path)
            obj["lineWidth"] = .number(Double(shape.lineWidth))
            obj["strokeStart"] = .number(Double(shape.strokeStart))
            obj["strokeEnd"] = .number(Double(shape.strokeEnd))
            obj["miterLimit"] = .number(Double(shape.miterLimit))
            obj["fillRule"] = .string(shape.fillRule.rawValue)
            obj["lineCap"] = .string(shape.lineCap.rawValue)
            obj["lineJoin"] = .string(shape.lineJoin.rawValue)
        }
        if let gradient = layer as? CAGradientLayer {
            obj["colors"] = .array(((gradient.colors as? [CGColor]) ?? []).map(encodeCGColor))
            obj["locations"] = .array((gradient.locations ?? []).map { .number($0.doubleValue) })
            obj["startPoint"] = encode(gradient.startPoint)
            obj["endPoint"] = encode(gradient.endPoint)
            obj["type"] = .string(gradient.type.rawValue)
        }
        if let text = layer as? CATextLayer {
            obj["string"] = encode(text.string)
            obj["fontSize"] = .number(Double(text.fontSize))
            obj["foregroundColor"] = encodeCGColor(text.foregroundColor)
            obj["alignmentMode"] = .string(text.alignmentMode.rawValue)
            obj["truncationMode"] = .string(text.truncationMode.rawValue)
        }
        if let emitter = layer as? CAEmitterLayer {
            obj["emitterShape"] = .string(emitter.emitterShape.rawValue)
            obj["emitterMode"] = .string(emitter.emitterMode.rawValue)
            obj["birthRate"] = .number(Double(emitter.birthRate))
        }
        return obj
    }

    static func encodeCGColor(_ color: CGColor?) -> JSONValue {
        guard let color else { return .null }
        let encoded = encodeColor(UIColor(cgColor: color))
        if encoded.objectValue != nil { return encoded }
        guard let components = color.components else { return .null }
        if components.count == 2 {
            let white = Double(components[0])
            return .object(["r": .number(white), "g": .number(white), "b": .number(white), "a": .number(Double(components[1]))])
        }
        guard components.count >= 4 else { return .null }
        return .object([
            "r": .number(Double(components[0])), "g": .number(Double(components[1])),
            "b": .number(Double(components[2])), "a": .number(Double(components[3])),
        ])
    }

    /// Whether a path is there at all, how many elements it holds and its box —
    /// enough for a plugin to prove its geometry landed without a screenshot.
    static func describePath(_ path: CGPath?) -> JSONValue {
        guard let path else { return .object(["empty": .bool(true), "elements": .number(0)]) }
        var elements = 0
        path.applyWithBlock { _ in elements += 1 }
        var description: [String: JSONValue] = [
            "empty": .bool(path.isEmpty),
            "elements": .number(Double(elements)),
        ]
        let bounds = path.boundingBox
        if !bounds.isNull, [bounds.origin.x, bounds.origin.y, bounds.width, bounds.height].allSatisfy(\.isFinite) {
            description["bounds"] = encode(bounds)
        }
        return .object(description)
    }

    static func encodeTransform3D(_ transform: CATransform3D) -> JSONValue {
        .object([
            "m11": .number(Double(transform.m11)), "m12": .number(Double(transform.m12)),
            "m13": .number(Double(transform.m13)), "m14": .number(Double(transform.m14)),
            "m21": .number(Double(transform.m21)), "m22": .number(Double(transform.m22)),
            "m23": .number(Double(transform.m23)), "m24": .number(Double(transform.m24)),
            "m31": .number(Double(transform.m31)), "m32": .number(Double(transform.m32)),
            "m33": .number(Double(transform.m33)), "m34": .number(Double(transform.m34)),
            "m41": .number(Double(transform.m41)), "m42": .number(Double(transform.m42)),
            "m43": .number(Double(transform.m43)), "m44": .number(Double(transform.m44)),
        ])
    }
}
import LurosCore
import Foundation

/// How a project's package is built, read off its `luros-project.json`:
/// luros-build from the project's build description, or a workspace's own
/// script (`external`, luros-build's `ExternalBuildDeclaration`). A
/// workspace — `kind: workspace`, or `buildSystem: external`, as the
/// agent's `ProjectBuildSystem` reads it — has no description; one that
/// declares no script, and a manifest of any other kind without a `build`,
/// have nothing to package yet. luros-build's `projectCheck` judges the
/// declaration itself.
enum ProjectBuildMethod: Equatable {
    case description
    case script
    case gradle
    case missingDescription
    case missingScript

    /// The kinds luros-build builds from a description.
    private static let buildableKinds: Set<String> = ["app", "tweak", "cli", "preferences"]

    init(manifest: JSONValue, projectRoot: URL? = nil) {
        let kind = manifest["kind"]?.stringValue
        if kind == "android" || manifest["buildSystem"]?.stringValue == "gradle" {
            self = .gradle
        } else if kind == "workspace" || manifest["buildSystem"]?.stringValue == "external" {
            if manifest["external"]?["script"]?.stringValue?.isEmpty == false {
                self = .script
            } else if let projectRoot, Self.isAndroidGradleDirectory(projectRoot) {
                self = .gradle
            } else {
                self = .missingScript
            }
        } else if let kind, Self.buildableKinds.contains(kind), case .object? = manifest["build"] {
            self = .description
        } else if let projectRoot, Self.isAndroidGradleDirectory(projectRoot) {
            self = .gradle
        } else {
            self = .missingDescription
        }
    }

    /// Detects whether `root` holds a standard Android Gradle application project
    /// (`settings.gradle(.kts)` plus an Android application module).
    static func isAndroidGradleDirectory(_ root: URL) -> Bool {
        let fm = FileManager.default
        let hasSettings = fm.fileExists(atPath: root.appendingPathComponent("settings.gradle.kts").path)
            || fm.fileExists(atPath: root.appendingPathComponent("settings.gradle").path)
        guard hasSettings else { return false }
        let candidates = [
            root.appendingPathComponent("app/build.gradle.kts"),
            root.appendingPathComponent("app/build.gradle"),
        ]
        for file in candidates where fm.fileExists(atPath: file.path) {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               text.contains("com.android.application") || text.contains("android {")
            {
                return true
            }
        }
        return false
    }

    /// When an empty workspace (no `external.script`, no iOS `build`) has an
    /// Android Gradle repo cloned into it, automatically upgrades its
    /// `luros-project.json` in place so every screen and tool agrees it is an
    /// Android project.
    @discardableResult
    static func syncAndroidManifestIfNeeded(
        at projectRoot: URL,
        manifestURL: URL,
        manifest: JSONValue,
    ) -> JSONValue {
        let kind = manifest["kind"]?.stringValue
        guard kind != "android",
              manifest["buildSystem"]?.stringValue != "gradle",
              manifest["external"]?["script"]?.stringValue?.isEmpty != false
        else {
            return manifest
        }
        if let kind, Self.buildableKinds.contains(kind), case .object? = manifest["build"] {
            return manifest
        }
        guard isAndroidGradleDirectory(projectRoot),
              case var .object(rootObj) = manifest
        else {
            return manifest
        }
        let appBuild = [
            projectRoot.appendingPathComponent("app/build.gradle.kts"),
            projectRoot.appendingPathComponent("app/build.gradle"),
        ].compactMap { try? String(contentsOf: $0, encoding: .utf8) }.first ?? ""

        let projectName = projectRoot.lastPathComponent
        let appID = extractQuotedValue(keys: ["applicationId", "namespace"], in: appBuild)
            ?? "com.luros.android.\(sanitizedIdentifierComponent(projectName))"
        let compileSdk = extractIntValue(keys: ["compileSdk", "compileSdkVersion"], in: appBuild) ?? 35
        let minSdk = extractIntValue(keys: ["minSdk", "minSdkVersion"], in: appBuild) ?? 24
        let targetSdk = extractIntValue(keys: ["targetSdk", "targetSdkVersion"], in: appBuild) ?? compileSdk
        let ndkEnabled = appBuild.contains("externalNativeBuild")

        var androidObj: [String: JSONValue] = [
            "applicationId": .string(appID),
            "module": .string("app"),
            "compileSdk": .number(Double(compileSdk)),
            "minSdk": .number(Double(minSdk)),
            "targetSdk": .number(Double(targetSdk)),
            "ndkEnabled": .bool(ndkEnabled),
        ]
        if let bt = extractQuotedValue(keys: ["buildToolsVersion"], in: appBuild) {
            androidObj["buildToolsVersion"] = .string(bt)
        }
        if let ndk = extractQuotedValue(keys: ["ndkVersion"], in: appBuild) {
            androidObj["ndkVersion"] = .string(ndk)
        }
        if let cmake = extractCMakeVersion(in: appBuild) {
            androidObj["cmakeVersion"] = .string(cmake)
        }
        if let gradle = extractWrapperGradleVersion(in: projectRoot) {
            androidObj["gradleVersion"] = .string(gradle)
        }

        rootObj["kind"] = .string("android")
        rootObj["buildSystem"] = .string("gradle")
        rootObj["android"] = .object(androidObj)
        let updated = JSONValue.object(rootObj)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let encoded = try? encoder.encode(updated) {
            try? encoded.write(to: manifestURL, options: .atomic)
        }
        return updated
    }

    private static func sanitizedIdentifierComponent(_ raw: String) -> String {
        let allowed = raw.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let s = String(String.UnicodeScalarView(allowed))
        if let first = s.first, first.isLetter { return s }
        return "app" + s
    }

    private static func extractQuotedValue(keys: [String], in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in keys where trimmed.hasPrefix(key) {
                for quote in ["\"", "'"] {
                    if let first = trimmed.firstIndex(of: Character(quote)),
                       let last = trimmed.lastIndex(of: Character(quote)),
                       first < last
                    {
                        let value = String(trimmed[trimmed.index(after: first) ..< last])
                        if !value.isEmpty { return value }
                    }
                }
            }
        }
        return nil
    }

    private static func extractIntValue(keys: [String], in text: String) -> Int? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in keys where trimmed.hasPrefix(key) {
                let tail = trimmed.dropFirst(key.count)
                guard let first = tail.first, first == " " || first == "=" || first == "(" else { continue }
                let digits = tail.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
                if let value = Int(digits), value > 0 { return value }
            }
        }
        return nil
    }

    private static func extractCMakeVersion(in text: String) -> String? {
        var inCMake = false
        var depth = 0
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !inCMake, trimmed.hasPrefix("cmake"), trimmed.contains("{") {
                inCMake = true
                depth = 1
                continue
            }
            if inCMake {
                if trimmed.hasPrefix("version"), let ver = extractQuotedValue(keys: ["version"], in: trimmed) {
                    return ver
                }
                depth += trimmed.filter { $0 == "{" }.count
                depth -= trimmed.filter { $0 == "}" }.count
                if depth <= 0 { inCMake = false }
            }
        }
        return nil
    }

    private static func extractWrapperGradleVersion(in root: URL) -> String? {
        let props = root.appendingPathComponent("gradle/wrapper/gradle-wrapper.properties")
        guard let text = try? String(contentsOf: props, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("distributionUrl"), let range = trimmed.range(of: "gradle-") else { continue }
            let version = trimmed[range.upperBound...].prefix(while: { $0.isNumber || $0 == "." })
            if !version.isEmpty { return String(version) }
        }
        return nil
    }

    var canBuild: Bool {
        self == .description || self == .script || self == .gradle
    }

    /// Why Distribute… is not offered, in a menu item's few words.
    var shortBlocker: String? {
        switch self {
        case .description, .script, .gradle: nil
        case .missingDescription: String(localized: "Needs a build description")
        case .missingScript: String(localized: "Needs a build script")
        }
    }

    /// Why the distribution page has no target, and what to do about it.
    var blocker: String? {
        switch self {
        case .description, .script, .gradle: nil
        case .missingDescription:
            String(localized: "This project needs a build description before it can be distributed. Ask your agent to add one.")
        case .missingScript:
            String(localized: "This workspace needs a build script before it can be distributed. Ask your agent to declare one that writes a package.")
        }
    }
}

import LurosCore
import LurosProtocol
import Darwin
import Foundation

/// Built-in first-class Android Gradle project templates offered by Luros.
public enum AndroidTemplateID: String, Codable, Sendable, CaseIterable {
    case kotlinViews = "com.fluoxetine.luros.android/kotlin-views"
    case kotlinCompose = "com.fluoxetine.luros.android/kotlin-compose"
    case kotlinNDKCMake = "com.fluoxetine.luros.android/kotlin-ndk-cmake"

    public var displayName: String {
        switch self {
        case .kotlinViews: "Android App (Kotlin)"
        case .kotlinCompose: "Android App (Jetpack Compose)"
        case .kotlinNDKCMake: "Android App (Kotlin + NDK C++)"
        }
    }

    public var summary: String {
        switch self {
        case .kotlinViews:
            "Standard Gradle + Kotlin Android app with zero heavy UI dependencies for fast on-device builds."
        case .kotlinCompose:
            "Standard Gradle + Jetpack Compose + Material 3 app compatible with Android Studio."
        case .kotlinNDKCMake:
            "Standard Gradle + Kotlin + C++17 JNI app built with NDK r27d and CMake externalNativeBuild."
        }
    }

    public var requiresNDK: Bool {
        self == .kotlinNDKCMake
    }

    public static let extensionID = "com.fluoxetine.luros.dev.android"
}

/// The `android` block in `luros-project.json` when `kind == "android"`.
public struct AndroidProjectConfig: Codable, Sendable, Equatable {
    public var templateID: String?
    public var applicationId: String
    public var module: String
    public var compileSdk: Int
    public var minSdk: Int
    public var targetSdk: Int
    public var ndkEnabled: Bool
    public var buildToolsVersion: String?
    public var gradleVersion: String?
    public var ndkVersion: String?
    public var cmakeVersion: String?
    public var maxHeapMB: Int?
    public var keystoreID: String?
    public var extraGradleArgs: [String]?

    public init(
        templateID: String? = nil,
        applicationId: String,
        module: String = "app",
        compileSdk: Int = 35,
        minSdk: Int = 24,
        targetSdk: Int = 35,
        ndkEnabled: Bool = false,
        buildToolsVersion: String? = nil,
        gradleVersion: String? = nil,
        ndkVersion: String? = nil,
        cmakeVersion: String? = nil,
        maxHeapMB: Int? = nil,
        keystoreID: String? = nil,
        extraGradleArgs: [String]? = nil
    ) {
        self.templateID = templateID
        self.applicationId = applicationId
        self.module = module
        self.compileSdk = compileSdk
        self.minSdk = minSdk
        self.targetSdk = targetSdk
        self.ndkEnabled = ndkEnabled
        self.buildToolsVersion = buildToolsVersion
        self.gradleVersion = gradleVersion
        self.ndkVersion = ndkVersion
        self.cmakeVersion = cmakeVersion
        self.maxHeapMB = maxHeapMB
        self.keystoreID = keystoreID
        self.extraGradleArgs = extraGradleArgs
    }
}

/// Top-level `luros-project.json` manifest for an Android Gradle project.
public struct AndroidProjectManifest: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var projectID: String
    public var kind: String
    public var buildSystem: String
    public var displayName: String?
    public var autoName: Bool?
    public var android: AndroidProjectConfig

    public init(
        schemaVersion: Int = ProjectStore.projectSchemaVersion,
        projectID: String,
        kind: String = "android",
        buildSystem: String = "gradle",
        displayName: String? = nil,
        autoName: Bool? = nil,
        android: AndroidProjectConfig
    ) {
        self.schemaVersion = schemaVersion
        self.projectID = projectID
        self.kind = kind
        self.buildSystem = buildSystem
        self.displayName = displayName
        self.autoName = autoName
        self.android = android
    }
}

/// Resolved Android project metadata, whether declared in `luros-project.json`
/// (`kind: "android"`) or auto-detected from an imported Gradle repository.
public struct ResolvedAndroidProject: Sendable, Equatable {
    public var projectID: String
    public var name: String
    public var root: URL
    public var config: AndroidProjectConfig
    public var autoDetected: Bool

    public init(
        projectID: String,
        name: String,
        root: URL,
        config: AndroidProjectConfig,
        autoDetected: Bool
    ) {
        self.projectID = projectID
        self.name = name
        self.root = root
        self.config = config
        self.autoDetected = autoDetected
    }
}

public enum AndroidProject {
    public static let kindName = "android"
    public static let buildSystemName = "gradle"

    public static let gitExcludes: [String] = [
        "/local.properties",
        "/.gradle/",
        "/build/",
        "/app/build/",
        "/app/.cxx/",
    ]

    /// Loads an explicit `kind: "android"` manifest from `root/luros-project.json`,
    /// or returns nil if the project is not an explicit Android project.
    public static func loadManifest(in root: URL) -> AndroidProjectManifest? {
        guard let data = try? ProjectFiles.read(ProjectStore.projectFileName, in: root) else {
            return nil
        }
        // persisted-read: read-only project probe; never written back on failure.
        guard let manifest = try? JSONDecoder().decode(AndroidProjectManifest.self, from: data),
              manifest.kind == kindName
        else {
            return nil
        }
        return manifest
    }

    /// Detects whether `root` is an Android Gradle project — either explicitly
    /// marked `kind: "android"` or an imported repository containing
    /// `settings.gradle(.kts)` and a Gradle Android module.
    public static func resolve(projectID: String, name: String, root: URL) -> ResolvedAndroidProject? {
        if let manifest = loadManifest(in: root) {
            return ResolvedAndroidProject(
                projectID: manifest.projectID,
                name: manifest.displayName ?? name,
                root: root,
                config: manifest.android,
                autoDetected: false
            )
        }
        let fm = FileManager.default
        let hasSettings = fm.fileExists(atPath: root.appendingPathComponent("settings.gradle.kts").path)
            || fm.fileExists(atPath: root.appendingPathComponent("settings.gradle").path)
        guard hasSettings else { return nil }

        let appBuildKts = root.appendingPathComponent("app/build.gradle.kts")
        let appBuildGroovy = root.appendingPathComponent("app/build.gradle")
        let buildFile: URL? = fm.fileExists(atPath: appBuildKts.path)
            ? appBuildKts
            : (fm.fileExists(atPath: appBuildGroovy.path) ? appBuildGroovy : nil)
        guard let buildFile, let buildText = try? String(contentsOf: buildFile, encoding: .utf8) else {
            return nil
        }
        guard buildText.contains("com.android.application") || buildText.contains("android {") else {
            return nil
        }

        let appID = extractQuotedValue(keys: ["applicationId", "namespace"], in: buildText)
            ?? "com.luros.android.\(sanitizedIdentifierComponent(name))"
        let ndkEnabled = buildText.contains("externalNativeBuild")
        let compileSdk = extractIntValue(keys: ["compileSdk", "compileSdkVersion"], in: buildText) ?? 35
        let minSdk = extractIntValue(keys: ["minSdk", "minSdkVersion"], in: buildText) ?? 24
        let targetSdk = extractIntValue(keys: ["targetSdk", "targetSdkVersion"], in: buildText) ?? compileSdk
        let buildToolsVersion = extractQuotedValue(keys: ["buildToolsVersion"], in: buildText)
        let ndkVersion = extractQuotedValue(keys: ["ndkVersion"], in: buildText)
        let cmakeVersion = extractCMakeVersion(in: buildText)
        let gradleVersion = extractWrapperGradleVersion(in: root)
        return ResolvedAndroidProject(
            projectID: projectID,
            name: name,
            root: root,
            config: AndroidProjectConfig(
                templateID: nil,
                applicationId: appID,
                module: "app",
                compileSdk: compileSdk,
                minSdk: minSdk,
                targetSdk: targetSdk,
                ndkEnabled: ndkEnabled,
                buildToolsVersion: buildToolsVersion,
                gradleVersion: gradleVersion,
                ndkVersion: ndkVersion,
                cmakeVersion: cmakeVersion
            ),
            autoDetected: true
        )
    }

    /// Ensures Android local-only files (`local.properties`, `.gradle/`, `.cxx/`)
    /// are excluded in `.git/info/exclude` without touching the repo's `.gitignore`.
    public static func appendGitExcludes(in root: URL) {
        let excludeURL = root.appendingPathComponent(".git/info/exclude")
        guard FileManager.default.fileExists(atPath: excludeURL.path),
              var text = try? String(contentsOf: excludeURL, encoding: .utf8)
        else { return }
        var changed = false
        for line in gitExcludes where !text.contains(line) {
            if !text.hasSuffix("\n") { text.append("\n") }
            text.append(line + "\n")
            changed = true
        }
        if changed {
            try? Data(text.utf8).write(to: excludeURL, options: .atomic)
        }
    }

    /// Generates all source, resource, and Gradle files for one of the three
    /// built-in Android templates inside `staging`.
    public static func writeTemplate(
        _ template: AndroidTemplateID,
        name: String,
        applicationId: String,
        config: AndroidProjectConfig? = nil,
        into staging: URL
    ) throws {
        let fm = FileManager.default
        let resolvedConfig = config ?? AndroidProjectConfig(
            templateID: template.rawValue,
            applicationId: applicationId,
            ndkEnabled: template.requiresNDK
        )
        let packagePath = applicationId.replacingOccurrences(of: ".", with: "/")
        let kotlinDir = staging.appendingPathComponent("app/src/main/java/\(packagePath)", isDirectory: true)
        let valuesDir = staging.appendingPathComponent("app/src/main/res/values", isDirectory: true)
        try fm.createDirectory(at: kotlinDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: valuesDir, withIntermediateDirectories: true)

        try writeText(settingsGradleKts(name: name), to: staging.appendingPathComponent("settings.gradle.kts"))
        try writeText(rootBuildGradleKts(template: template), to: staging.appendingPathComponent("build.gradle.kts"))
        try writeText(gradleProperties(compileSdk: resolvedConfig.compileSdk), to: staging.appendingPathComponent("gradle.properties"))
        try writeText(
            appBuildGradleKts(template: template, applicationId: applicationId, config: resolvedConfig),
            to: staging.appendingPathComponent("app/build.gradle.kts")
        )
        try writeText(manifestXML(), to: staging.appendingPathComponent("app/src/main/AndroidManifest.xml"))
        try writeText(stringsXML(appName: name), to: valuesDir.appendingPathComponent("strings.xml"))
        try writeText(gitignore(), to: staging.appendingPathComponent(".gitignore"))

        switch template {
        case .kotlinViews:
            try writeText(
                mainActivityViews(packageName: applicationId, appName: name),
                to: kotlinDir.appendingPathComponent("MainActivity.kt")
            )
        case .kotlinCompose:
            try writeText(
                mainActivityCompose(packageName: applicationId, appName: name),
                to: kotlinDir.appendingPathComponent("MainActivity.kt")
            )
        case .kotlinNDKCMake:
            let cppDir = staging.appendingPathComponent("app/src/main/cpp", isDirectory: true)
            try fm.createDirectory(at: cppDir, withIntermediateDirectories: true)
            let libName = sanitizedIdentifierComponent(name)
            try writeText(
                cmakeLists(libName: libName),
                to: cppDir.appendingPathComponent("CMakeLists.txt")
            )
            try writeText(
                nativeLibCPP(packageName: applicationId),
                to: cppDir.appendingPathComponent("native-lib.cpp")
            )
            try writeText(
                mainActivityNDK(packageName: applicationId, appName: name, libName: libName),
                to: kotlinDir.appendingPathComponent("MainActivity.kt")
            )
        }
    }

    private static func writeText(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private static func sanitizedIdentifierComponent(_ raw: String) -> String {
        let lower = raw.lowercased()
        let allowed = lower.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let s = String(String.UnicodeScalarView(allowed))
        if let first = s.first, first.isLetter {
            return s
        }
        return "app" + s
    }

    private static func extractQuotedValue(keys: [String], in text: String) -> String? {
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            for key in keys where trimmed.hasPrefix(key) {
                for quote in ["\"", "'"] {
                    if let firstQuote = trimmed.firstIndex(of: Character(quote)),
                       let lastQuote = trimmed.lastIndex(of: Character(quote)),
                       firstQuote < lastQuote
                    {
                        let value = String(trimmed[trimmed.index(after: firstQuote) ..< lastQuote])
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
            guard trimmed.hasPrefix("distributionUrl") else { continue }
            guard let range = trimmed.range(of: "gradle-") else { continue }
            let after = trimmed[range.upperBound...]
            let version = after.prefix(while: { $0.isNumber || $0 == "." })
            if !version.isEmpty { return String(version) }
        }
        return nil
    }

    private static func settingsGradleKts(name: String) -> String {
        """
        pluginManagement {
            repositories {
                google()
                mavenCentral()
                gradlePluginPortal()
            }
        }

        dependencyResolutionManagement {
            repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
            repositories {
                google()
                mavenCentral()
            }
        }

        rootProject.name = "\(name)"
        include(":app")
        """
    }

    private static func rootBuildGradleKts(template: AndroidTemplateID) -> String {
        switch template {
        case .kotlinViews, .kotlinNDKCMake:
            return """
            plugins {
                id("com.android.application") version "8.5.2" apply false
                id("org.jetbrains.kotlin.android") version "1.9.24" apply false
            }
            """
        case .kotlinCompose:
            return """
            plugins {
                id("com.android.application") version "8.5.2" apply false
                id("org.jetbrains.kotlin.android") version "1.9.24" apply false
            }
            """
        }
    }

    private static func gradleProperties(compileSdk: Int = 35) -> String {
        let suppress = compileSdk >= 35 ? "\nandroid.suppressUnsupportedCompileSdk=\(compileSdk)" : ""
        return """
        org.gradle.daemon=false
        org.gradle.jvmargs=-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -XX:+UseG1GC -XX:+UseStringDeduplication -XX:MaxRAMPercentage=80.0 -Dfile.encoding=UTF-8
        org.gradle.parallel=false
        org.gradle.workers.max=2
        org.gradle.native=false
        org.gradle.vfs.watch=false
        kotlin.daemon.enabled=false
        kotlin.compiler.execution.strategy=in-process
        android.useAndroidX=true
        android.nonTransitiveRClass=true\(suppress)
        """
    }

    private static func appBuildGradleKts(
        template: AndroidTemplateID,
        applicationId: String,
        config: AndroidProjectConfig
    ) -> String {
        let compileSdk = config.compileSdk
        let targetSdk = config.targetSdk
        let minSdk = config.minSdk
        let buildTools = config.buildToolsVersion ?? "35.0.1"
        let ndkVersion = config.ndkVersion ?? "27.3.13750724"
        let cmakeVersion = config.cmakeVersion ?? "3.22.1"

        switch template {
        case .kotlinViews:
            return """
            plugins {
                id("com.android.application")
                id("org.jetbrains.kotlin.android")
            }

            android {
                namespace = "\(applicationId)"
                compileSdk = \(compileSdk)
                buildToolsVersion = "\(buildTools)"

                defaultConfig {
                    applicationId = "\(applicationId)"
                    minSdk = \(minSdk)
                    targetSdk = \(targetSdk)
                    versionCode = 1
                    versionName = "1.0.0"
                }

                buildTypes {
                    release {
                        isMinifyEnabled = false
                    }
                }

                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }

                kotlinOptions {
                    jvmTarget = "17"
                }
            }

            dependencies {
            }
            """
        case .kotlinCompose:
            return """
            plugins {
                id("com.android.application")
                id("org.jetbrains.kotlin.android")
            }

            android {
                namespace = "\(applicationId)"
                compileSdk = \(compileSdk)
                buildToolsVersion = "\(buildTools)"

                defaultConfig {
                    applicationId = "\(applicationId)"
                    minSdk = \(minSdk)
                    targetSdk = \(targetSdk)
                    versionCode = 1
                    versionName = "1.0.0"
                }

                buildFeatures {
                    compose = true
                }

                composeOptions {
                    kotlinCompilerExtensionVersion = "1.5.14"
                }

                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }

                kotlinOptions {
                    jvmTarget = "17"
                }
            }

            dependencies {
                implementation(platform("androidx.compose:compose-bom:2024.06.00"))
                implementation("androidx.activity:activity-compose:1.9.0")
                implementation("androidx.compose.ui:ui")
                implementation("androidx.compose.material3:material3")
            }
            """
        case .kotlinNDKCMake:
            return """
            plugins {
                id("com.android.application")
                id("org.jetbrains.kotlin.android")
            }

            android {
                namespace = "\(applicationId)"
                compileSdk = \(compileSdk)
                buildToolsVersion = "\(buildTools)"
                ndkVersion = "\(ndkVersion)"

                defaultConfig {
                    applicationId = "\(applicationId)"
                    minSdk = \(minSdk)
                    targetSdk = \(targetSdk)
                    versionCode = 1
                    versionName = "1.0.0"

                    ndk {
                        abiFilters += listOf("arm64-v8a")
                    }

                    externalNativeBuild {
                        cmake {
                            cppFlags += "-std=c++17"
                            arguments += "-DANDROID_STL=c++_static"
                        }
                    }
                }

                externalNativeBuild {
                    cmake {
                        path = file("src/main/cpp/CMakeLists.txt")
                        version = "\(cmakeVersion)"
                    }
                }

                compileOptions {
                    sourceCompatibility = JavaVersion.VERSION_17
                    targetCompatibility = JavaVersion.VERSION_17
                }

                kotlinOptions {
                    jvmTarget = "17"
                }
            }

            dependencies {
            }
            """
        }
    }

    private static func manifestXML() -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <manifest xmlns:android="http://schemas.android.com/apk/res/android">
            <application
                android:allowBackup="true"
                android:label="@string/app_name">
                <activity
                    android:name=".MainActivity"
                    android:exported="true">
                    <intent-filter>
                        <action android:name="android.intent.action.MAIN" />
                        <category android:name="android.intent.category.LAUNCHER" />
                    </intent-filter>
                </activity>
            </application>
        </manifest>
        """
    }

    private static func stringsXML(appName: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <resources>
            <string name="app_name">\(appName)</string>
        </resources>
        """
    }

    private static func gitignore() -> String {
        """
        .gradle/
        local.properties
        build/
        app/build/
        app/.cxx/
        *.iml
        .idea/
        """
    }

    private static func mainActivityViews(packageName: String, appName: String) -> String {
        """
        package \(packageName)

        import android.app.Activity
        import android.graphics.Color
        import android.os.Build
        import android.os.Bundle
        import android.widget.LinearLayout
        import android.widget.TextView

        class MainActivity : Activity() {
            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)

                val root = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setBackgroundColor(Color.parseColor("#0B1020"))
                    setPadding(48, 120, 48, 48)
                }

                val title = TextView(this).apply {
                    text = "\(appName)"
                    textSize = 24f
                    setTextColor(Color.parseColor("#38BDF8"))
                }

                val detail = TextView(this).apply {
                    text = buildString {
                        appendLine()
                        appendLine("Built with Luros Android Toolchain")
                        appendLine("Device: ${Build.MANUFACTURER} ${Build.MODEL}")
                        appendLine("Android ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT})")
                        appendLine("Kotlin: ${KotlinVersion.CURRENT}")
                    }
                    textSize = 15f
                    setTextColor(Color.parseColor("#E2E8F0"))
                }

                root.addView(title)
                root.addView(detail)
                setContentView(root)
            }
        }
        """
    }

    private static func mainActivityCompose(packageName: String, appName: String) -> String {
        """
        package \(packageName)

        import android.os.Bundle
        import androidx.activity.ComponentActivity
        import androidx.activity.compose.setContent
        import androidx.compose.foundation.layout.Arrangement
        import androidx.compose.foundation.layout.Column
        import androidx.compose.foundation.layout.fillMaxSize
        import androidx.compose.foundation.layout.padding
        import androidx.compose.material3.Button
        import androidx.compose.material3.MaterialTheme
        import androidx.compose.material3.Surface
        import androidx.compose.material3.Text
        import androidx.compose.runtime.getValue
        import androidx.compose.runtime.mutableIntStateOf
        import androidx.compose.runtime.remember
        import androidx.compose.runtime.setValue
        import androidx.compose.ui.Alignment
        import androidx.compose.ui.Modifier
        import androidx.compose.ui.unit.dp

        class MainActivity : ComponentActivity() {
            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)
                setContent {
                    MaterialTheme {
                        Surface(modifier = Modifier.fillMaxSize()) {
                            var count by remember { mutableIntStateOf(0) }
                            Column(
                                modifier = Modifier.fillMaxSize().padding(24.dp),
                                verticalArrangement = Arrangement.Center,
                                horizontalAlignment = Alignment.CenterHorizontally
                            ) {
                                Text(text = "\(appName)", style = MaterialTheme.typography.headlineMedium)
                                Text(text = "Tapped $count times", modifier = Modifier.padding(vertical = 16.dp))
                                Button(onClick = { count++ }) {
                                    Text("Increment")
                                }
                            }
                        }
                    }
                }
            }
        }
        """
    }

    private static func cmakeLists(libName: String) -> String {
        """
        cmake_minimum_required(VERSION 3.22.1)
        project("\(libName)" LANGUAGES CXX)

        add_library(\(libName) SHARED
            native-lib.cpp
        )

        find_library(log-lib log)

        target_link_options(\(libName) PRIVATE "-Wl,-z,max-page-size=16384")

        target_link_libraries(\(libName)
            ${log-lib}
        )
        """
    }

    private static func nativeLibCPP(packageName: String) -> String {
        let jniPkg = packageName.replacingOccurrences(of: "_", with: "_1").replacingOccurrences(of: ".", with: "_")
        return """
        #include <android/log.h>
        #include <jni.h>
        #include <string>

        extern "C" JNIEXPORT jstring JNICALL
        Java_\(jniPkg)_MainActivity_nativeGreeting(JNIEnv *env, jobject /* this */) {
            std::string msg = "Hello from C++17 NDK (16KB aligned)";
            __android_log_print(ANDROID_LOG_INFO, "LurosNDK", "%s", msg.c_str());
            return env->NewStringUTF(msg.c_str());
        }
        """
    }

    private static func mainActivityNDK(packageName: String, appName: String, libName: String) -> String {
        """
        package \(packageName)

        import android.app.Activity
        import android.graphics.Color
        import android.os.Bundle
        import android.widget.LinearLayout
        import android.widget.TextView

        class MainActivity : Activity() {
            companion object {
                init {
                    System.loadLibrary("\(libName)")
                }
            }

            private external fun nativeGreeting(): String

            override fun onCreate(savedInstanceState: Bundle?) {
                super.onCreate(savedInstanceState)

                val root = LinearLayout(this).apply {
                    orientation = LinearLayout.VERTICAL
                    setBackgroundColor(Color.parseColor("#0B1020"))
                    setPadding(48, 120, 48, 48)
                }

                val title = TextView(this).apply {
                    text = "\(appName)"
                    textSize = 24f
                    setTextColor(Color.parseColor("#38BDF8"))
                }

                val body = TextView(this).apply {
                    text = "\\n" + nativeGreeting()
                    textSize = 16f
                    setTextColor(Color.parseColor("#34D399"))
                }

                root.addView(title)
                root.addView(body)
                setContentView(root)
            }
        }
        """
    }
}

public extension ProjectStore {
    /// Creates a first-class Android Gradle project from one of the built-in
    /// templates under `Projects/<name>/`, initializing a clean git repository
    /// with local Android files excluded in `.git/info/exclude`.
    func createAndroid(
        name: String,
        template: AndroidTemplateID,
        applicationId: String,
        compileSdk: Int = 35,
        minSdk: Int = 24,
        targetSdk: Int? = nil,
        buildToolsVersion: String? = nil,
        gradleVersion: String? = nil,
        ndkVersion: String? = nil,
        cmakeVersion: String? = nil,
        automaticallyName: Bool = false
    ) throws -> ProjectCreateResponse {
        if let problem = ProjectName.validate(name) {
            throw LurosError(.badRequest, problem.reason)
        }
        try dataFolder.makeLevels(to: projectsDirectory)
        let destination = projectsDirectory.appendingPathComponent(name)
        let staging = projectsDirectory.appendingPathComponent(".creating-" + UUID().uuidString)
        guard mkdir(staging.path, 0o755) == 0 else {
            throw LurosError(.internal, "could not create the Android project")
        }
        defer { try? FileManager.default.removeItem(at: staging) }

        let id = UUID().uuidString.lowercased()
        let config = AndroidProjectConfig(
            templateID: template.rawValue,
            applicationId: applicationId,
            module: "app",
            compileSdk: compileSdk,
            minSdk: minSdk,
            targetSdk: targetSdk ?? compileSdk,
            ndkEnabled: template.requiresNDK,
            buildToolsVersion: buildToolsVersion,
            gradleVersion: gradleVersion,
            ndkVersion: template.requiresNDK ? ndkVersion : nil,
            cmakeVersion: template.requiresNDK ? cmakeVersion : nil
        )
        let manifest = AndroidProjectManifest(
            projectID: id,
            displayName: name,
            autoName: automaticallyName,
            android: config
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(manifest)
        try manifestData.write(to: staging.appendingPathComponent(Self.projectFileName), options: .atomic)

        try AndroidProject.writeTemplate(
            template,
            name: name,
            applicationId: applicationId,
            config: config,
            into: staging
        )
        try EmptyRepository.make(in: staging)
        AndroidProject.appendGitExcludes(in: staging)

        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw LurosError(.conflict, "A project with this name already exists. Choose another name.")
        }
        return ProjectCreateResponse(projectID: id, name: name, path: destination.path)
    }
}

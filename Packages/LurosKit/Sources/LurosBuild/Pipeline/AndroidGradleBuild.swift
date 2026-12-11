import LurosCore
import LurosProject
import LurosProtocol
import Darwin
import Foundation

@_silgen_name("proc_pidpath")
private func androidProcPidPath(
    _ pid: Int32,
    _ buffer: UnsafeMutableRawPointer,
    _ bufferSize: UInt32,
) -> Int32

/// Builds a standard Android Gradle project (`kind: "android"` or an imported
/// repository containing `settings.gradle(.kts)`) on-device via OpenJDK 17 +
/// `libwx_jit.dylib` + Gradle 8.7 + retargeted `aapt2` / CMake / NDK, verifies
/// the produced APK with `apksigner`, and records an `ArtifactRecord` with
/// `format == BuildArtifact.apkFormat` (`"apk"`).
public enum AndroidGradleBuild {
    public struct SigningCredentials: Sendable {
        public var keystorePath: String
        public var alias: String
        public var storePassword: String
        public var keyPassword: String

        public init(keystorePath: String, alias: String, storePassword: String, keyPassword: String) {
            self.keystorePath = keystorePath
            self.alias = alias
            self.storePassword = storePassword
            self.keyPassword = keyPassword
        }
    }

    public struct Inputs: Sendable {
        public var buildID: String
        public var project: ResolvedAndroidProject
        public var configuration: ConfigurationName
        public var bootstrap: Bootstrap
        public var workDirectory: URL
        public var installRoot: String
        public var home: String
        public var timestamp: Int64
        public var signing: SigningCredentials?

        public init(
            buildID: String,
            project: ResolvedAndroidProject,
            configuration: ConfigurationName,
            bootstrap: Bootstrap,
            workDirectory: URL,
            installRoot: String,
            home: String,
            timestamp: Int64 = Int64(Date().timeIntervalSince1970),
            signing: SigningCredentials? = nil
        ) {
            self.buildID = buildID
            self.project = project
            self.configuration = configuration
            self.bootstrap = bootstrap
            self.workDirectory = workDirectory
            self.installRoot = installRoot
            self.home = home
            self.timestamp = timestamp
            self.signing = signing
        }
    }

    public static func run(
        inputs: Inputs,
        store: ProjectStore,
        reporter: BuildReporter,
        cancellation: BuildCancellation
    ) throws -> ArtifactRecord {
        let dataFolder = store.dataFolder
        let runtime = try resolveRuntime(dataFolder: dataFolder, installRoot: inputs.installRoot, project: inputs.project)

        reporter.stage("check", product: nil)
        let platformJar = runtime.sdkRoot.appendingPathComponent("platforms/android-\(inputs.project.config.compileSdk)/android.jar")
        guard FileManager.default.fileExists(atPath: platformJar.path) else {
            throw BuildFailure("Android SDK Platform API \(inputs.project.config.compileSdk) is not installed. Install it in Settings ▸ Environment ▸ Android.")
        }
        if inputs.configuration == .release,
           inputs.signing == nil,
           !Self.projectHasOwnReleaseSigning(project: inputs.project)
        {
            throw BuildFailure("Release APK signing is not configured. Select or create a Release Keystore in Distribute… or Settings ▸ Environment ▸ Android.")
        }
        if inputs.project.config.ndkEnabled {
            if let ndkProblem = Self.validateNDKAndCMake(for: inputs.project, sdkRoot: runtime.sdkRoot) {
                throw BuildFailure(ndkProblem)
            }
        }

        BuildCleanup.prune(
            projectID: inputs.project.projectID,
            keeping: inputs.buildID,
            in: store.buildsDirectory,
            log: { reporter.log($0) }
        )

        let work = inputs.workDirectory
        let packagesDir = work.appendingPathComponent("package", isDirectory: true)
        let tmpDir = work.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.removeItem(at: work)
        try FileManager.default.createDirectory(at: packagesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let logURL = work.appendingPathComponent("build.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: logURL)
        defer { try? logHandle?.close() }
        let log = { (line: String) in
            reporter.log(line)
            logHandle?.write(Data((line + "\n").utf8))
        }

        // Write local.properties outside git tracking (ignored via .git/info/exclude).
        AndroidProject.appendGitExcludes(in: inputs.project.root)
        let localPropsURL = inputs.project.root.appendingPathComponent("local.properties")
        try Data("sdk.dir=\(runtime.sdkRoot.path)\n".utf8).write(to: localPropsURL, options: .atomic)

        let taskName = inputs.configuration == .debug
            ? ":\(inputs.project.config.module):assembleDebug"
            : ":\(inputs.project.config.module):assembleRelease"
        let profile = Self.savedPerformanceProfile(dataFolder: dataFolder)
        let isReleaseR8 = inputs.configuration == .release && Self.projectUsesR8(project: inputs.project)
        let budget = runtime.buildBudget(
            profile: profile,
            project: inputs.project,
            isReleaseR8: isReleaseR8,
        )

        var args: [String] = [
            taskName,
            "--no-daemon",
            "--console=plain",
            "-Dorg.gradle.native=false",
            "-Dorg.gradle.vfs.watch=false",
            "-Dorg.gradle.jvmargs=\(runtime.gradleJVMArgsString(tmpDir: tmpDir, budget: budget))",
            // Kotlin Gradle Plugin reads project properties (`-P`), not JVM `-D`
            // properties; passing `-P` forces compilation in-process inside the
            // Gradle daemon JVM so it shares the full elastic heap and CompressedOops
            // instead of spawning a separate constrained KotlinCompileDaemon.
            "-Pkotlin.compiler.execution.strategy=in-process",
            "-Dkotlin.daemon.enabled=false",
            "-Dkotlin.compiler.execution.strategy=in-process",
            "-Pandroid.aapt2FromMavenOverride=\(runtime.aapt2.path)",
        ]
        if isReleaseR8 || !AndroidGradleBuild.ResolvedRuntime.hasGradleProperty("org.gradle.parallel", in: inputs.project.root) {
            args.append("-Dorg.gradle.parallel=false")
        }
        let extraArgs = inputs.project.config.extraGradleArgs ?? []
        let hasExplicitCLIWorkers = extraArgs.contains(where: { $0.hasPrefix("--max-workers") || $0.hasPrefix("-Dorg.gradle.workers.max") })
        let hasGradlePropWorkers = AndroidGradleBuild.ResolvedRuntime.hasGradleProperty("org.gradle.workers.max", in: inputs.project.root)
        if !hasExplicitCLIWorkers, (isReleaseR8 || profile == .conservative || !hasGradlePropWorkers) {
            args.append("--max-workers=\(budget.maxWorkers)")
        }

        // Inject Release signing via a temporary init script in work/tmp so
        // credentials never touch the project directory or git history.
        var initScriptURL: URL?
        if inputs.configuration == .release, let signing = inputs.signing {
            let script = tmpDir.appendingPathComponent("luros-release-signing.init.gradle")
            try Data(releaseSigningInitScript().utf8).write(to: script, options: .atomic)
            args.append(contentsOf: ["--init-script", script.path])
            initScriptURL = script
            _ = signing
        }
        defer {
            if let initScriptURL {
                try? FileManager.default.removeItem(at: initScriptURL)
            }
        }

        if let extra = inputs.project.config.extraGradleArgs {
            args.append(contentsOf: extra)
        }

        var env = runtime.environment(tmpDir: tmpDir)
        if inputs.configuration == .release, let signing = inputs.signing {
            env["LUROS_ANDROID_KEYSTORE"] = signing.keystorePath
            env["LUROS_ANDROID_KEY_ALIAS"] = signing.alias
            env["LUROS_ANDROID_STORE_PASS"] = signing.storePassword
            env["LUROS_ANDROID_KEY_PASS"] = signing.keyPassword
        }

        reporter.stage("gradle", product: inputs.project.config.module)
        // Gradle's single-use daemon detaches into its own session (`setsid`),
        // so cancelling or retrying a build can leave an older daemon alive in
        // memory. Stop any orphaned daemon for this Gradle home before starting
        // a new one so two multi-GB JVMs never overlap on mobile RAM.
        stopOrphanedGradleDaemons(runtime: runtime, tmpDir: tmpDir, log: log)
        defer {
            if cancellation.isCancelled {
                stopOrphanedGradleDaemons(runtime: runtime, tmpDir: tmpDir, log: { _ in })
            }
        }
        let r8Tag = budget.isReleaseR8 ? " + R8 guard" : ""
        log("Android toolchain: Gradle \(runtime.gradleVersion), Build-Tools \(runtime.buildToolsVersion), SDK API \(inputs.project.config.compileSdk), profile \(budget.profile.rawValue)\(r8Tag), \(budget.processors) CPUs (nice +\(budget.niceValue)), heap \(budget.softHeapMB)m soft / \(budget.hardHeapMB)m max")
        let invocation: ToolInvocation
        if let launcherJar = runtime.gradleLauncherJar {
            let javaArgs = runtime.gradleLauncherJVMArguments(tmpDir: tmpDir)
                + ["-classpath", launcherJar.path, "org.gradle.launcher.GradleMain"]
                + args
            invocation = ToolInvocation(
                executable: runtime.javaBin.path,
                arguments: javaArgs,
                workingDirectory: inputs.project.root.path,
                environment: env,
                niceValue: budget.niceValue
            )
        } else {
            invocation = ToolInvocation(
                executable: runtime.shellPath,
                arguments: [runtime.gradleBin.path] + args,
                workingDirectory: inputs.project.root.path,
                environment: env,
                niceValue: budget.niceValue
            )
        }
        log("$ \(invocation.displayLine)")
        let result = try ToolRunner.run(invocation, cancellation: cancellation, onLine: log)
        let diagnostics = parseDiagnostics(result.output, projectRoot: inputs.project.root.path)
        diagnostics.forEach { reporter.diagnostic($0) }
        guard result.succeeded else {
            throw BuildFailure("Gradle \(taskName) failed with status \(result.status)", diagnostics: diagnostics)
        }
        if cancellation.isCancelled {
            throw BuildCancelled()
        }

        reporter.stage("package", product: nil)
        let variant = inputs.configuration == .debug ? "debug" : "release"
        let apkSearchDir = inputs.project.root
            .appendingPathComponent(inputs.project.config.module, isDirectory: true)
            .appendingPathComponent("build/outputs/apk/\(variant)", isDirectory: true)
        let builtAPK = try findAPK(in: apkSearchDir)
        let stagedAPK = packagesDir.appendingPathComponent(builtAPK.lastPathComponent)
        try FileManager.default.copyItem(at: builtAPK, to: stagedAPK)

        reporter.stage("verify", product: nil)
        if FileManager.default.fileExists(atPath: runtime.apksignerJar.path) {
            let verifyInvocation = ToolInvocation(
                executable: runtime.javaBin.path,
                arguments: [
                    "-XX:ReservedCodeCacheSize=32m",
                    "-XX:-UseCompressedClassPointers",
                    "-XX:+UseCompressedOops",
                    "-Xmx256m",
                    "-jar", runtime.apksignerJar.path,
                    "verify", "--verbose", stagedAPK.path,
                ],
                workingDirectory: work.path,
                environment: env
            )
            let verifyResult = try ToolRunner.run(verifyInvocation, cancellation: cancellation, onLine: log)
            guard verifyResult.succeeded else {
                throw BuildFailure("APK signature verification failed (apksigner status \(verifyResult.status))")
            }
        }

        let badging = readAPKBadging(aapt2: runtime.aapt2, apk: stagedAPK, env: env, workDir: work, cancellation: cancellation)
        let packageID = badging.packageID ?? inputs.project.config.applicationId
        let version = badging.versionName ?? "1.0.0"

        let apkData = try Data(contentsOf: stagedAPK)
        let digest = CanonicalJSON.sha256Tag(apkData)
        let byteCount = Int64(apkData.count)

        let record = ArtifactRecord(
            version: ArtifactRecord.version,
            artifactID: inputs.buildID,
            buildID: inputs.buildID,
            projectID: inputs.project.projectID,
            configuration: inputs.configuration.rawValue,
            bootstrap: inputs.bootstrap.rawValue,
            path: stagedAPK.path,
            digest: digest,
            byteCount: byteCount,
            packageID: packageID,
            packageVersion: version,
            architecture: "arm64-v8a",
            format: BuildArtifact.apkFormat,
            buildDigest: digest,
            packagingDigest: digest,
            buildSystem: .external,
            toolchain: nil,
            sdk: nil,
            template: nil,
            products: [],
            dsyms: [],
            log: logURL.path,
            loadCheck: nil,
            createdAt: Date(timeIntervalSince1970: TimeInterval(inputs.timestamp)),
            packageFiles: nil
        )
        try ArtifactStore(store: store).save(record)
        return record
    }

    // MARK: Runtime environment

    public struct BuildBudget: Sendable, Equatable {
        public let profile: AndroidBuildPerformanceProfile
        public let processors: Int
        public let niceValue: Int32
        public let softHeapMB: Int
        public let hardHeapMB: Int
        public let maxWorkers: Int
        public let isReleaseR8: Bool
    }

    public struct ResolvedRuntime: Sendable {
        public let javaHome: URL
        public let javaBin: URL
        public let sdkRoot: URL
        public let gradleBin: URL
        public let gradleLauncherJar: URL?
        public let gradleVersion: String
        public let gradleHome: URL
        public let buildToolsVersion: String
        public let aapt2: URL
        public let apksignerJar: URL
        public let shimDylib: URL?
        public let shellPath: String
        public let installRoot: String

        /// Computes balanced CPU, scheduling priority, worker count, and soft/hard
        /// JVM heap budgets so heavy Kotlin/R8 builds stay fast without starving
        /// SpringBoard or triggering system-wide iOS Jetsam kills.
        public func buildBudget(
            profile: AndroidBuildPerformanceProfile,
            project: ResolvedAndroidProject?,
            isReleaseR8: Bool,
        ) -> BuildBudget {
            let ncpu = max(2, ProcessInfo.processInfo.activeProcessorCount)
            let totalMB = max(1024, Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024)))

            let baseProcs: Int
            let nice: Int32
            let softRatio: Double
            let hardRatio: Double
            let reserveSystemMB: Int
            let defaultWorkers: Int

            switch profile {
            case .conservative:
                baseProcs = max(2, min(3, ncpu - 3))
                nice = 15
                softRatio = 0.34
                hardRatio = 0.44
                reserveSystemMB = 2800
                defaultWorkers = 1
            case .balanced:
                baseProcs = max(2, ncpu - 2)
                nice = 10
                softRatio = 0.40
                hardRatio = 0.48
                reserveSystemMB = 2600
                defaultWorkers = totalMB >= 5000 ? 2 : 1
            case .fast:
                baseProcs = max(2, ncpu - 1)
                nice = 5
                softRatio = 0.50
                hardRatio = 0.60
                reserveSystemMB = 2048
                defaultWorkers = totalMB >= 5000 ? 2 : 1
            }

            let processors = isReleaseR8 ? max(2, baseProcs - 1) : baseProcs
            let maxWorkers = isReleaseR8 ? 1 : defaultWorkers

            let hardHeapMB: Int
            let softHeapMB: Int
            if let explicit = project?.config.maxHeapMB, explicit > 0 {
                hardHeapMB = max(256, explicit)
                softHeapMB = max(256, Int(Double(hardHeapMB) * 0.8))
            } else {
                let byPercent = Int(Double(totalMB) * hardRatio)
                let byReserve = max(1024, totalMB - reserveSystemMB)
                hardHeapMB = max(768, min(byPercent, byReserve))
                softHeapMB = min(hardHeapMB, max(512, Int(Double(totalMB) * softRatio)))
            }

            return BuildBudget(
                profile: profile,
                processors: processors,
                niceValue: nice,
                softHeapMB: softHeapMB,
                hardHeapMB: hardHeapMB,
                maxWorkers: maxWorkers,
                isReleaseR8: isReleaseR8,
            )
        }

        /// Thin outer Gradle client JVM args: under `--no-daemon`, Gradle forks a
        /// single-use build daemon sized by `-Dorg.gradle.jvmargs=...`, so the
        /// outer `GradleMain` shell only relays CLI args/logs and stays tiny.
        public func gradleLauncherJVMArguments(tmpDir: URL) -> [String] {
            [
                "-XX:ReservedCodeCacheSize=32m",
                "-XX:-UseCompressedClassPointers",
                "-XX:+UseCompressedOops",
                "-Xmx128m",
                "-XX:MaxMetaspaceSize=96m",
                "-Dorg.gradle.appname=gradle",
                "-Dorg.gradle.native=false",
                "-Djava.io.tmpdir=\(tmpDir.path)",
            ]
        }

        /// Matching `org.gradle.jvmargs` value passed to Gradle's single-use daemon:
        /// - `-XX:-UseCompressedClassPointers` + `-XX:+UseCompressedOops` (~32% heap saved)
        /// - `-XX:ActiveProcessorCount=<N>` automatically scales R8 ForkJoinPool, G1GC,
        ///   and C1/C2 JIT compiler threads so iOS / SpringBoard always keep spare cores
        /// - `-XX:SoftMaxHeapSize` + `-Xmx` + `-XX:G1PeriodicGCInterval=15000` let G1
        ///   stay lean and uncommit pages back to iOS while preserving ≥2 GB system cushion
        /// - Unlimited Metaspace (no `MaxMetaspaceSize` cap)
        public func gradleJVMArgsString(tmpDir: URL, budget: BuildBudget) -> String {
            "-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -XX:+UseG1GC -XX:+UseStringDeduplication -XX:ActiveProcessorCount=\(budget.processors) -XX:G1PeriodicGCInterval=15000 -XX:MinHeapFreeRatio=10 -XX:MaxHeapFreeRatio=25 -XX:SoftMaxHeapSize=\(budget.softHeapMB)m -Xmx\(budget.hardHeapMB)m -Dfile.encoding=UTF-8 -Dorg.gradle.native=false -Djava.io.tmpdir=\(tmpDir.path)"
        }

        public func environment(tmpDir: URL) -> [String: String] {
            let launcherOpts = "-XX:ReservedCodeCacheSize=32m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops -Xmx128m -XX:MaxMetaspaceSize=96m -Dorg.gradle.native=false -Djava.io.tmpdir=\(tmpDir.path)"
            var env: [String: String] = [
                "JAVA_HOME": javaHome.path,
                "ANDROID_HOME": sdkRoot.path,
                "ANDROID_SDK_ROOT": sdkRoot.path,
                "GRADLE_USER_HOME": gradleHome.path,
                "LUROS_SH": shellPath,
                "TMPDIR": tmpDir.path,
                "HOME": gradleHome.deletingLastPathComponent().path,
                "GRADLE_OPTS": launcherOpts,
                // Inherited by every forked child JVM (Gradle single-use daemon, Kotlin
                // worker, R8/D8, apksigner) so none ever attempts compressed class space
                // while still keeping 32-bit CompressedOops for lower heap usage.
                "JAVA_TOOL_OPTIONS": "-XX:ReservedCodeCacheSize=64m -XX:-UseCompressedClassPointers -XX:+UseCompressedOops",
            ]
            let prefix = installRoot == "/" ? "" : installRoot
            env["PATH"] = [
                javaHome.appendingPathComponent("bin").path,
                sdkRoot.appendingPathComponent("platform-tools").path,
                "\(prefix)/usr/bin",
                "\(prefix)/bin",
                "/usr/bin",
                "/bin",
            ].joined(separator: ":")
            if let shimDylib {
                env["DYLD_INSERT_LIBRARIES"] = shimDylib.path
            }
            return env
        }

        public static func hasGradleProperty(_ key: String, in root: URL) -> Bool {
            let props = root.appendingPathComponent("gradle.properties")
            guard let text = try? String(contentsOf: props, encoding: .utf8) else { return false }
            for rawLine in text.split(separator: "\n") {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("#"), !line.hasPrefix("!") else { continue }
                if line.hasPrefix("\(key)=") || line.hasPrefix("\(key) ") || line.hasPrefix("\(key):") {
                    return true
                }
            }
            return false
        }
    }

    public static func savedPerformanceProfile(dataFolder: DataFolder) -> AndroidBuildPerformanceProfile {
        struct PartialRegistry: Decodable {
            var buildPerformanceProfile: AndroidBuildPerformanceProfile?
        }
        guard let data = try? Data(contentsOf: dataFolder.androidRegistry) else { return .balanced }
        // persisted-read: read-only performance profile probe; defaults to balanced.
        let decoded = try? JSONDecoder().decode(PartialRegistry.self, from: data)
        return decoded?.buildPerformanceProfile ?? .balanced
    }

    /// Detects whether the module's Gradle script enables R8 minification for Release.
    public static func projectUsesR8(project: ResolvedAndroidProject) -> Bool {
        let modDir = project.root.appendingPathComponent(project.config.module, isDirectory: true)
        let candidates = [
            modDir.appendingPathComponent("build.gradle.kts"),
            modDir.appendingPathComponent("build.gradle"),
        ]
        guard let text = candidates.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first else {
            return false
        }
        let cleaned = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            if let range = line.range(of: "//") { return String(line[..<range.lowerBound]) }
            return String(line)
        }.joined(separator: "\n")
        return cleaned.range(of: #"(?:isMinifyEnabled|minifyEnabled)\s*=?\s*true"#, options: .regularExpression) != nil
    }

    public static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let a = lhs.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" }).map { Int($0) ?? -1 }
        let b = rhs.split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "+" }).map { Int($0) ?? -1 }
        let count = max(a.count, b.count)
        for i in 0 ..< count {
            let av = i < a.count ? a[i] : 0
            let bv = i < b.count ? b[i] : 0
            if av != bv {
                return av < bv ? .orderedAscending : .orderedDescending
            }
        }
        return lhs.compare(rhs)
    }

    public static func savedDefaultVersions(dataFolder: DataFolder) -> [String: String] {
        struct PartialRegistry: Decodable {
            var defaultVersions: [String: String]?
        }
        guard let data = try? Data(contentsOf: dataFolder.androidRegistry) else { return [:] }
        // persisted-read: read-only default version lookup; never written back.
        let decoded = try? JSONDecoder().decode(PartialRegistry.self, from: data)
        return decoded?.defaultVersions ?? [:]
    }

    public static func installedPlatforms(in sdkRoot: URL) -> [Int] {
        let dir = sdkRoot.appendingPathComponent("platforms", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.compactMap { name -> Int? in
            guard name.hasPrefix("android-"),
                  let api = Int(name.dropFirst("android-".count)),
                  FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(name)/android.jar").path)
            else { return nil }
            return api
        }.sorted(by: >)
    }

    public static func installedBuildTools(in sdkRoot: URL) -> [String] {
        let dir = sdkRoot.appendingPathComponent("build-tools", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { ver in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(ver)/aapt2").path)
        }.sorted { compareVersions($0, $1) == .orderedDescending }
    }

    public static func installedGradles(in gradleRoot: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: gradleRoot.path)) ?? []
        return names.filter { ver in
            gradleBinaryURL(version: ver, in: gradleRoot) != nil
        }.sorted { compareVersions($0, $1) == .orderedDescending }
    }

    public static func installedNDKs(in sdkRoot: URL) -> [String] {
        let dir = sdkRoot.appendingPathComponent("ndk", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { ver in
            FileManager.default.fileExists(
                atPath: dir.appendingPathComponent("\(ver)/toolchains/llvm/prebuilt/darwin-x86_64/bin/clang").path
            )
        }.sorted { compareVersions($0, $1) == .orderedDescending }
    }

    public static func installedCMakes(in sdkRoot: URL) -> [String] {
        let dir = sdkRoot.appendingPathComponent("cmake", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        return names.filter { ver in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(ver)/bin/cmake").path)
        }.sorted { compareVersions($0, $1) == .orderedDescending }
    }

    private static func gradleBinaryURL(version: String, in gradleRoot: URL) -> URL? {
        let fm = FileManager.default
        let primary = gradleRoot.appendingPathComponent("\(version)/gradle-\(version)/bin/gradle")
        if fm.fileExists(atPath: primary.path) { return primary }
        let alt = gradleRoot.appendingPathComponent("\(version)/bin/gradle")
        if fm.fileExists(atPath: alt.path) { return alt }
        return nil
    }

    /// Validates that required NDK and CMake versions are installed for an NDK-enabled project.
    public static func validateNDKAndCMake(for project: ResolvedAndroidProject, sdkRoot: URL) -> String? {
        let cmakes = installedCMakes(in: sdkRoot)
        if let wantedCMake = project.config.cmakeVersion, !wantedCMake.isEmpty {
            if !cmakes.contains(wantedCMake) {
                return "CMake \(wantedCMake) is required by this project. Install it in Settings ▸ Environment ▸ Android."
            }
        } else if cmakes.isEmpty {
            return "CMake is required for this NDK project. Install CMake in Settings ▸ Environment ▸ Android."
        }

        let ndks = installedNDKs(in: sdkRoot)
        if let wantedNDK = project.config.ndkVersion, !wantedNDK.isEmpty {
            if !ndks.contains(wantedNDK) {
                return "Android NDK \(wantedNDK) is required by this project. Install it in Settings ▸ Environment ▸ Android."
            }
        } else if ndks.isEmpty {
            return "Android NDK is required for this project. Install an NDK version in Settings ▸ Environment ▸ Android."
        }
        return nil
    }

    public static func resolveRuntime(
        dataFolder: DataFolder,
        installRoot: String,
        project: ResolvedAndroidProject? = nil
    ) throws -> ResolvedRuntime {
        let fm = FileManager.default
        let javaHome = dataFolder.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk", isDirectory: true)
        let altJavaHome = dataFolder.androidJDK.appendingPathComponent("17", isDirectory: true)
        let resolvedJavaHome = fm.fileExists(atPath: javaHome.appendingPathComponent("bin/java").path)
            ? javaHome
            : altJavaHome
        let javaBin = resolvedJavaHome.appendingPathComponent("bin/java")
        guard fm.fileExists(atPath: javaBin.path) else {
            throw BuildFailure("OpenJDK 17 is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }

        let defaults = savedDefaultVersions(dataFolder: dataFolder)
        let sdkRoot = dataFolder.androidSDK

        // Resolve Build-Tools: project explicit -> matching compileSdk major -> user default -> highest installed.
        let buildToolsInstalled = installedBuildTools(in: sdkRoot)
        guard !buildToolsInstalled.isEmpty else {
            throw BuildFailure("Android Build-Tools is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }
        let selectedBuildTools: String
        if let requested = project?.config.buildToolsVersion, !requested.isEmpty {
            if buildToolsInstalled.contains(requested) {
                selectedBuildTools = requested
            } else if project?.autoDetected == false {
                throw BuildFailure("Android Build-Tools \(requested) is not installed. Install it in Settings ▸ Environment ▸ Android.")
            } else {
                selectedBuildTools = defaults["buildTools"].flatMap { buildToolsInstalled.contains($0) ? $0 : nil }
                    ?? buildToolsInstalled[0]
            }
        } else if let api = project?.config.compileSdk,
                  let matchingMajor = buildToolsInstalled.first(where: { $0.hasPrefix("\(api).") })
        {
            selectedBuildTools = matchingMajor
        } else if let pref = defaults["buildTools"], buildToolsInstalled.contains(pref) {
            selectedBuildTools = pref
        } else {
            selectedBuildTools = buildToolsInstalled[0]
        }
        let aapt2 = sdkRoot.appendingPathComponent("build-tools/\(selectedBuildTools)/aapt2")
        let apksignerJar = sdkRoot.appendingPathComponent("build-tools/\(selectedBuildTools)/lib/apksigner.jar")

        // Resolve Gradle: project explicit -> user default -> highest installed.
        let gradlesInstalled = installedGradles(in: dataFolder.androidGradle)
        guard !gradlesInstalled.isEmpty else {
            throw BuildFailure("Gradle is not installed. Install the Android Base Suite in Settings ▸ Environment ▸ Android.")
        }
        let selectedGradle: String
        if let requested = project?.config.gradleVersion, !requested.isEmpty {
            if gradlesInstalled.contains(requested) {
                selectedGradle = requested
            } else if project?.autoDetected == false {
                throw BuildFailure("Gradle \(requested) is not installed. Install Gradle \(requested) in Settings ▸ Environment ▸ Android.")
            } else {
                selectedGradle = defaults["gradle"].flatMap { gradlesInstalled.contains($0) ? $0 : nil }
                    ?? gradlesInstalled[0]
            }
        } else if let pref = defaults["gradle"], gradlesInstalled.contains(pref) {
            selectedGradle = pref
        } else {
            selectedGradle = gradlesInstalled[0]
        }
        guard let resolvedGradle = gradleBinaryURL(version: selectedGradle, in: dataFolder.androidGradle) else {
            throw BuildFailure("Gradle \(selectedGradle) is not installed. Install it in Settings ▸ Environment ▸ Android.")
        }
        let gradleLibDir = resolvedGradle.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("lib", isDirectory: true)
        let gradleLauncherJar: URL? = ((try? fm.contentsOfDirectory(atPath: gradleLibDir.path)) ?? [])
            .sorted()
            .first(where: { $0.hasPrefix("gradle-launcher-") && $0.hasSuffix(".jar") })
            .map { gradleLibDir.appendingPathComponent($0) }

        let prefix = installRoot == "/" ? "" : installRoot
        let shellCandidates = ["\(prefix)/usr/bin/dash", "\(prefix)/bin/sh", "\(prefix)/usr/bin/sh", "/bin/sh"]
        let shellPath = shellCandidates.first { fm.isExecutableFile(atPath: $0) } ?? "\(prefix)/usr/bin/dash"

        let shimCandidates: [URL] = [
            URL(fileURLWithPath: "\(prefix)/Applications/Luros.app/Frameworks/libwx_jit.dylib"),
            URL(fileURLWithPath: "\(prefix)/Applications/Luros.app/libwx_jit.dylib"),
            dataFolder.android.appendingPathComponent("libwx_jit.dylib"),
        ]
        let shim = shimCandidates.first { fm.fileExists(atPath: $0.path) }

        return ResolvedRuntime(
            javaHome: resolvedJavaHome,
            javaBin: javaBin,
            sdkRoot: sdkRoot,
            gradleBin: resolvedGradle,
            gradleLauncherJar: gradleLauncherJar,
            gradleVersion: selectedGradle,
            gradleHome: dataFolder.androidGradleHome,
            buildToolsVersion: selectedBuildTools,
            aapt2: aapt2,
            apksignerJar: apksignerJar,
            shimDylib: shim,
            shellPath: shellPath,
            installRoot: installRoot
        )
    }

    // MARK: Helpers

    /// Stops any detached Gradle daemon left behind by a previously cancelled
    /// or aborted build under this `GRADLE_USER_HOME`, preventing two multi-GB
    /// JVMs from coexisting and triggering system-wide iOS Jetsam kills.
    private static func stopOrphanedGradleDaemons(
        runtime: ResolvedRuntime,
        tmpDir: URL,
        log: (String) -> Void
    ) {
        let daemonDir = runtime.gradleHome.appendingPathComponent("daemon", isDirectory: true)
        guard FileManager.default.fileExists(atPath: daemonDir.path),
              let versionDirs = try? FileManager.default.contentsOfDirectory(atPath: daemonDir.path)
        else { return }
        var livePIDs: [pid_t] = []
        for ver in versionDirs {
            let verDir = daemonDir.appendingPathComponent(ver, isDirectory: true)
            guard let files = try? FileManager.default.contentsOfDirectory(atPath: verDir.path) else { continue }
            for name in files where name.hasPrefix("daemon-") && name.hasSuffix(".out.log") {
                let raw = name.dropFirst("daemon-".count).dropLast(".out.log".count)
                guard let pid = pid_t(raw), pid > 1, kill(pid, 0) == 0 else { continue }
                var pathBuf = [CChar](repeating: 0, count: 4096)
                let len = androidProcPidPath(pid, &pathBuf, UInt32(pathBuf.count))
                guard len > 0 else { continue }
                let exe = String(cString: pathBuf)
                guard exe.hasSuffix("/java") || exe.contains("/Android/jdk/") else { continue }
                livePIDs.append(pid)
            }
        }
        guard !livePIDs.isEmpty else { return }
        log("Stopping \(livePIDs.count) lingering Gradle daemon(s) before starting build…")
        for pid in livePIDs {
            _ = kill(pid, SIGTERM)
        }
        // Give SIGTERM up to 2s to release locks cleanly, then SIGKILL stragglers.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if livePIDs.allSatisfy({ kill($0, 0) != 0 }) {
                return
            }
            usleep(100_000)
        }
        for pid in livePIDs where kill(pid, 0) == 0 {
            _ = kill(pid, SIGKILL)
        }
        _ = tmpDir
    }

    private static func findAPK(in directory: URL) throws -> URL {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let apks = names.filter { $0.hasSuffix(".apk") }.sorted()
        guard let first = apks.first else {
            throw BuildFailure("Gradle finished without writing an .apk into \(directory.lastPathComponent)")
        }
        return directory.appendingPathComponent(first)
    }

    private static func readAPKBadging(
        aapt2: URL,
        apk: URL,
        env: [String: String],
        workDir: URL,
        cancellation: BuildCancellation
    ) -> (packageID: String?, versionName: String?) {
        let invocation = ToolInvocation(
            executable: aapt2.path,
            arguments: ["dump", "badging", apk.path],
            workingDirectory: workDir.path,
            environment: env
        )
        guard let result = try? ToolRunner.run(invocation, cancellation: cancellation), result.succeeded else {
            return (nil, nil)
        }
        guard let line = result.output.split(separator: "\n").first(where: { $0.hasPrefix("package:") }) else {
            return (nil, nil)
        }
        func extract(_ key: String) -> String? {
            guard let range = line.range(of: "\(key)='") else { return nil }
            let rest = line[range.upperBound...]
            guard let end = rest.firstIndex(of: "'") else { return nil }
            return String(rest[..<end])
        }
        return (extract("name"), extract("versionName"))
    }

    /// Parses kotlinc (`e: file:///path:line:col msg`), javac/clang (`path:line:col: error: msg`),
    /// and CMake errors into structured `ProjectDiagnostic` items.
    public static func parseDiagnostics(_ output: String, projectRoot: String) -> [ProjectDiagnostic] {
        var diagnostics: [ProjectDiagnostic] = []
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("e: ") || line.hasPrefix("w: ") {
                let severity: DiagnosticSeverity = line.hasPrefix("e: ") ? .error : .warning
                let body = String(line.dropFirst(3))
                if body.hasPrefix("file://") {
                    let stripped = String(body.dropFirst("file://".count))
                    let parts = stripped.split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                    if parts.count >= 3 {
                        let path = relativePath(String(parts[0]), projectRoot: projectRoot)
                        let lineNum = Int(parts[1])
                        let rest = parts.count >= 4 ? String(parts[3]).trimmingCharacters(in: .whitespaces) : String(parts[2])
                        diagnostics.append(ProjectDiagnostic(
                            code: "android.kotlinc",
                            severity: severity,
                            message: rest,
                            file: path,
                            line: lineNum
                        ))
                        continue
                    }
                }
                diagnostics.append(ProjectDiagnostic(
                    code: "android.kotlinc",
                    severity: severity,
                    message: body
                ))
            } else if line.contains("CMake Error") {
                diagnostics.append(ProjectDiagnostic(
                    code: "android.cmake",
                    severity: .error,
                    message: line.trimmingCharacters(in: .whitespaces)
                ))
            }
        }
        return diagnostics
    }

    private static func relativePath(_ path: String, projectRoot: String) -> String {
        if path.hasPrefix(projectRoot + "/") {
            return String(path.dropFirst(projectRoot.count + 1))
        }
        return path
    }

    // MARK: Signing helpers

    private struct StoredSigningSecret: Codable {
        var id: String
        var alias: String
        var storePassword: String
        var keyPassword: String
    }

    /// Loads saved credentials for the project's bound managed keystore
    /// (`android.keystoreID` in `luros-project.json`), if present and intact.
    public static func resolveSigning(for project: ResolvedAndroidProject, dataFolder: DataFolder) -> SigningCredentials? {
        guard let rawID = project.config.keystoreID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty
        else { return nil }
        let cleanID = rawID.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard cleanID == rawID else { return nil }
        let ksURL = dataFolder.androidKeystores.appendingPathComponent("\(cleanID).jks")
        let secretURL = dataFolder.androidKeystores.appendingPathComponent("\(cleanID).signing.json")
        guard FileManager.default.fileExists(atPath: ksURL.path),
              let data = try? Data(contentsOf: secretURL),
              let secret = try? JSONCoding.decode(StoredSigningSecret.self, from: data),
              !secret.alias.isEmpty,
              !secret.storePassword.isEmpty,
              !secret.keyPassword.isEmpty
        else { return nil }
        return SigningCredentials(
            keystorePath: ksURL.path,
            alias: secret.alias,
            storePassword: secret.storePassword,
            keyPassword: secret.keyPassword
        )
    }

    /// Detects whether the project's Gradle script already declares a Release
    /// `signingConfig` (for imported repositories that manage their own signing).
    public static func projectHasOwnReleaseSigning(project: ResolvedAndroidProject) -> Bool {
        let moduleDir = project.root.appendingPathComponent(project.config.module, isDirectory: true)
        let candidates = [
            moduleDir.appendingPathComponent("build.gradle.kts"),
            moduleDir.appendingPathComponent("build.gradle"),
        ]
        guard let text = candidates.compactMap({ try? String(contentsOf: $0, encoding: .utf8) }).first else {
            return false
        }
        let cleaned = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                if let range = line.range(of: "//") {
                    return String(line[..<range.lowerBound])
                }
                return String(line)
            }
            .joined(separator: "\n")
        let hasSigningConfigs = cleaned.contains("signingConfigs")
        let assignsSigning = cleaned.contains("signingConfig =")
            || cleaned.contains("signingConfig=")
            || cleaned.range(of: #"signingConfig\s+signingConfigs\."#, options: .regularExpression) != nil
        return hasSigningConfigs && assignsSigning
    }

    private static func releaseSigningInitScript() -> String {
        """
        allprojects {
            plugins.withId("com.android.application") {
                def ks = System.getenv("LUROS_ANDROID_KEYSTORE")
                def alias = System.getenv("LUROS_ANDROID_KEY_ALIAS")
                def sp = System.getenv("LUROS_ANDROID_STORE_PASS")
                def kp = System.getenv("LUROS_ANDROID_KEY_PASS")
                if (ks && alias && sp && kp) {
                    def sc = android.signingConfigs.maybeCreate("lurosRelease")
                    sc.storeFile = file(ks)
                    sc.storePassword = sp
                    sc.keyAlias = alias
                    sc.keyPassword = kp
                    android.buildTypes.maybeCreate("release").signingConfig = sc
                }
            }
        }
        """
    }
}

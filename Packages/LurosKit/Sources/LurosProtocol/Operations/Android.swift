// Android development environment, release keystore management, and wireless
// ADB device operations. Served by luros-environment (and routed through
// EnvironmentHandler in lurosd-session).

import Foundation

/// Logical Android runtime components installed into `~/Documents/com.fluoxetine.luros/Android/`.
public enum AndroidComponentKind: String, Codable, Sendable, CaseIterable {
    case jdk
    case platform
    case buildTools
    case platformTools
    case gradle
    case cmake
    case ndk
}

/// One installable Android component offered in the catalog.
public struct AndroidCatalogItem: Codable, Sendable, Equatable {
    public var id: String
    public var kind: AndroidComponentKind
    public var displayName: String
    public var version: String
    public var requiredForBase: Bool
    public var downloadBytes: Int64
    public var notes: String?

    public init(
        id: String,
        kind: AndroidComponentKind,
        displayName: String,
        version: String,
        requiredForBase: Bool,
        downloadBytes: Int64,
        notes: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.version = version
        self.requiredForBase = requiredForBase
        self.downloadBytes = downloadBytes
        self.notes = notes
    }
}

/// One installed Android component recorded in `Android/registry.json`.
public struct AndroidInstalledComponent: Codable, Sendable, Equatable {
    public var id: String
    public var kind: AndroidComponentKind
    public var version: String
    /// Relative path inside `~/Documents/com.fluoxetine.luros/Android/` so
    /// roothide bootstrap renames never invalidate stored records.
    public var relativePath: String
    public var digest: String
    public var installedAt: Date
    public var selfTestPassed: Bool

    public init(
        id: String,
        kind: AndroidComponentKind,
        version: String,
        relativePath: String,
        digest: String,
        installedAt: Date,
        selfTestPassed: Bool
    ) {
        self.id = id
        self.kind = kind
        self.version = version
        self.relativePath = relativePath
        self.digest = digest
        self.installedAt = installedAt
        self.selfTestPassed = selfTestPassed
    }
}

public struct AndroidStatusRequest: OperationRequest {
    public typealias Response = AndroidStatusResponse
    public static let operation = AppOperation.androidStatus
    public init() {}
}

/// Resource budget profile for on-device Android Gradle / R8 builds.
public enum AndroidBuildPerformanceProfile: String, Codable, Sendable, CaseIterable {
    /// Lowest CPU/RAM pressure: 2–3 cores, nice +15, 1 worker, 38%/50% RAM soft/hard.
    case conservative
    /// Default balance: reserves 2 cores for iOS, nice +10, 45%/60% RAM soft/hard,
    /// and automatically throttles Release + R8 builds by 1 extra core and 1 worker.
    case balanced
    /// Maximum speed: reserves 1 core for iOS, nice +5, 55%/68% RAM soft/hard.
    case fast
}

public struct AndroidStatusResponse: Codable, Sendable, Equatable {
    public var baseReady: Bool
    public var ndkReady: Bool
    public var components: [AndroidInstalledComponent]
    public var mirrorBaseURL: String?
    /// Active default version per component kind (`platform`, `buildTools`, `gradle`, `cmake`, `ndk`).
    public var defaultVersions: [String: String]?
    /// Build performance profile (`conservative`, `balanced`, `fast`); defaults to `balanced`.
    public var buildPerformanceProfile: AndroidBuildPerformanceProfile?

    public init(
        baseReady: Bool,
        ndkReady: Bool,
        components: [AndroidInstalledComponent],
        mirrorBaseURL: String? = nil,
        defaultVersions: [String: String]? = nil,
        buildPerformanceProfile: AndroidBuildPerformanceProfile? = nil
    ) {
        self.baseReady = baseReady
        self.ndkReady = ndkReady
        self.components = components
        self.mirrorBaseURL = mirrorBaseURL
        self.defaultVersions = defaultVersions
        self.buildPerformanceProfile = buildPerformanceProfile
    }
}

/// Updates preferred default versions (keyed by `AndroidComponentKind.rawValue`)
/// and/or the build performance profile in `Android/registry.json`.
public struct AndroidSetDefaultsRequest: OperationRequest {
    public typealias Response = AndroidStatusResponse
    public static let operation = AppOperation.androidSetDefaults
    public var defaultVersions: [String: String]
    public var buildPerformanceProfile: AndroidBuildPerformanceProfile?

    public init(
        defaultVersions: [String: String] = [:],
        buildPerformanceProfile: AndroidBuildPerformanceProfile? = nil
    ) {
        self.defaultVersions = defaultVersions
        self.buildPerformanceProfile = buildPerformanceProfile
    }
}

public struct AndroidCatalogRequest: OperationRequest {
    public typealias Response = AndroidCatalogResponse
    public static let operation = AppOperation.androidCatalog
    public init() {}
}

public struct AndroidCatalogResponse: Codable, Sendable, Equatable {
    public var items: [AndroidCatalogItem]

    public init(items: [AndroidCatalogItem]) {
        self.items = items
    }
}

/// Installs one or more Android components (or a preset: `base` / `ndk`).
public struct AndroidInstallRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.androidInstall
    public var componentIDs: [String]
    public var mirrorBaseURL: String?

    public init(componentIDs: [String], mirrorBaseURL: String? = nil) {
        self.componentIDs = componentIDs
        self.mirrorBaseURL = mirrorBaseURL
    }
}

public struct AndroidRemoveRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.androidRemove
    public var componentIDs: [String]

    public init(componentIDs: [String]) {
        self.componentIDs = componentIDs
    }
}

public struct AndroidSelfTestRequest: OperationRequest {
    public typealias Response = TaskHandle
    public static let operation = AppOperation.androidSelfTest
    public var includeNDK: Bool

    public init(includeNDK: Bool = false) {
        self.includeNDK = includeNDK
    }
}

/// One Android device reported by `adb devices -l`.
public struct AndroidDevice: Codable, Sendable, Equatable {
    public var serial: String
    public var state: String
    public var model: String?
    public var product: String?
    public var transportID: String?

    public init(
        serial: String,
        state: String,
        model: String? = nil,
        product: String? = nil,
        transportID: String? = nil
    ) {
        self.serial = serial
        self.state = state
        self.model = model
        self.product = product
        self.transportID = transportID
    }
}

public struct AndroidDevicesRequest: OperationRequest {
    public typealias Response = AndroidDevicesResponse
    public static let operation = AppOperation.androidDevices
    public init() {}
}

public struct AndroidDevicesResponse: Codable, Sendable, Equatable {
    public var devices: [AndroidDevice]

    public init(devices: [AndroidDevice]) {
        self.devices = devices
    }
}

/// Android 11+ wireless debugging pairing (`adb pair <host:port> <code>`).
public struct AndroidPairRequest: OperationRequest {
    public typealias Response = AndroidADBCommandResponse
    public static let operation = AppOperation.androidPair
    public var address: String
    public var pairingCode: String

    public init(address: String, pairingCode: String) {
        self.address = address
        self.pairingCode = pairingCode
    }
}

/// Wireless ADB TCP/IP connection (`adb connect <host:port>`).
public struct AndroidConnectRequest: OperationRequest {
    public typealias Response = AndroidADBCommandResponse
    public static let operation = AppOperation.androidConnect
    public var address: String

    public init(address: String) {
        self.address = address
    }
}

public struct AndroidADBCommandResponse: Codable, Sendable, Equatable {
    public var succeeded: Bool
    public var output: String

    public init(succeeded: Bool, output: String) {
        self.succeeded = succeeded
        self.output = output
    }
}

/// Installs an `.apk` (by `artifactID` or relative/canonical path) to a
/// connected wireless-ADB Android device, optionally launching its main activity.
public struct AndroidInstallAPKRequest: OperationRequest {
    public typealias Response = AndroidInstallAPKResponse
    public static let operation = AppOperation.androidInstallAPK
    public var serial: String?
    public var artifactID: String?
    public var apkPath: String?
    public var launchComponent: String?

    public init(
        serial: String? = nil,
        artifactID: String? = nil,
        apkPath: String? = nil,
        launchComponent: String? = nil
    ) {
        self.serial = serial
        self.artifactID = artifactID
        self.apkPath = apkPath
        self.launchComponent = launchComponent
    }
}

public struct AndroidInstallAPKResponse: Codable, Sendable, Equatable {
    public var serial: String
    public var output: String
    public var launched: Bool

    public init(serial: String, output: String, launched: Bool) {
        self.serial = serial
        self.output = output
        self.launched = launched
    }
}

/// Reads recent `adb logcat -d` lines from a connected Android device.
public struct AndroidLogcatRequest: OperationRequest {
    public typealias Response = AndroidLogcatResponse
    public static let operation = AppOperation.androidLogcat
    public var serial: String?
    public var filterSpec: String?
    public var lines: Int
    public var clearBeforeRead: Bool

    public init(
        serial: String? = nil,
        filterSpec: String? = nil,
        lines: Int = 200,
        clearBeforeRead: Bool = false
    ) {
        self.serial = serial
        self.filterSpec = filterSpec
        self.lines = lines
        self.clearBeforeRead = clearBeforeRead
    }
}

public struct AndroidLogcatResponse: Codable, Sendable, Equatable {
    public var serial: String
    public var text: String

    public init(serial: String, text: String) {
        self.serial = serial
        self.text = text
    }
}

public struct AndroidKeystoreSummary: Codable, Sendable, Equatable {
    public var id: String
    public var alias: String
    public var relativePath: String
    public var managed: Bool
    public var createdAt: Date

    public init(
        id: String,
        alias: String,
        relativePath: String,
        managed: Bool,
        createdAt: Date
    ) {
        self.id = id
        self.alias = alias
        self.relativePath = relativePath
        self.managed = managed
        self.createdAt = createdAt
    }
}

public struct AndroidKeystoreListRequest: OperationRequest {
    public typealias Response = AndroidKeystoreListResponse
    public static let operation = AppOperation.androidKeystoreList
    public init() {}
}

public struct AndroidKeystoreListResponse: Codable, Sendable, Equatable {
    public var keystores: [AndroidKeystoreSummary]

    public init(keystores: [AndroidKeystoreSummary]) {
        self.keystores = keystores
    }
}

public struct AndroidKeystoreCreateRequest: OperationRequest {
    public typealias Response = AndroidKeystoreSummary
    public static let operation = AppOperation.androidKeystoreCreate
    public var id: String
    public var alias: String
    public var distinguishedName: String
    public var storePassword: String
    public var keyPassword: String

    public init(
        id: String,
        alias: String = "release",
        distinguishedName: String = "CN=Luros Android Release,O=Luros,C=US",
        storePassword: String,
        keyPassword: String
    ) {
        self.id = id
        self.alias = alias
        self.distinguishedName = distinguishedName
        self.storePassword = storePassword
        self.keyPassword = keyPassword
    }
}

public extension LurosService {
    func androidStatus() async throws -> AndroidStatusResponse {
        try await send(AndroidStatusRequest())
    }

    func androidCatalog() async throws -> AndroidCatalogResponse {
        try await send(AndroidCatalogRequest())
    }

    func androidInstall(componentIDs: [String], mirrorBaseURL: String? = nil) async throws -> TaskHandle {
        try await send(AndroidInstallRequest(componentIDs: componentIDs, mirrorBaseURL: mirrorBaseURL))
    }

    func androidRemove(componentIDs: [String]) async throws -> TaskHandle {
        try await send(AndroidRemoveRequest(componentIDs: componentIDs))
    }

    func androidSelfTest(includeNDK: Bool = false) async throws -> TaskHandle {
        try await send(AndroidSelfTestRequest(includeNDK: includeNDK))
    }

    func androidDevices() async throws -> AndroidDevicesResponse {
        try await send(AndroidDevicesRequest())
    }

    func androidPair(address: String, pairingCode: String) async throws -> AndroidADBCommandResponse {
        try await send(AndroidPairRequest(address: address, pairingCode: pairingCode))
    }

    func androidConnect(address: String) async throws -> AndroidADBCommandResponse {
        try await send(AndroidConnectRequest(address: address))
    }

    func androidInstallAPK(
        serial: String? = nil,
        artifactID: String? = nil,
        apkPath: String? = nil,
        launchComponent: String? = nil
    ) async throws -> AndroidInstallAPKResponse {
        try await send(AndroidInstallAPKRequest(
            serial: serial,
            artifactID: artifactID,
            apkPath: apkPath,
            launchComponent: launchComponent
        ))
    }

    func androidLogcat(
        serial: String? = nil,
        filterSpec: String? = nil,
        lines: Int = 200,
        clearBeforeRead: Bool = false
    ) async throws -> AndroidLogcatResponse {
        try await send(AndroidLogcatRequest(
            serial: serial,
            filterSpec: filterSpec,
            lines: lines,
            clearBeforeRead: clearBeforeRead
        ))
    }

    func androidKeystoreList() async throws -> AndroidKeystoreListResponse {
        try await send(AndroidKeystoreListRequest())
    }

    func androidSetDefaults(
        _ defaultVersions: [String: String] = [:],
        buildPerformanceProfile: AndroidBuildPerformanceProfile? = nil
    ) async throws -> AndroidStatusResponse {
        try await send(AndroidSetDefaultsRequest(
            defaultVersions: defaultVersions,
            buildPerformanceProfile: buildPerformanceProfile
        ))
    }

    func androidKeystoreCreate(
        id: String,
        alias: String = "release",
        distinguishedName: String = "CN=Luros Android Release,O=Luros,C=US",
        storePassword: String,
        keyPassword: String
    ) async throws -> AndroidKeystoreSummary {
        try await send(AndroidKeystoreCreateRequest(
            id: id,
            alias: alias,
            distinguishedName: distinguishedName,
            storePassword: storePassword,
            keyPassword: keyPassword
        ))
    }
}

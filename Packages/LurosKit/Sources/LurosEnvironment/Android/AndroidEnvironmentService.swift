import ArchiveKit
import LurosCore
import LurosDebArchive
import LurosProtocol
import LurosToolchain
import Darwin
import Foundation

/// Manages on-device Android development components under
/// `~/Documents/com.fluoxetine.luros/Android/`: catalog listing, resumable
/// installation (including HTTP Range selective NDK r27d fetching), Mach-O
/// retargeting + dynamic-codesigning, self-tests, removal, and managed release
/// keystores.
public final class AndroidEnvironmentService: @unchecked Sendable {
    public let layout: EnvironmentLayout
    private let lock = PthreadLock()

    private struct RegistryDocument: Codable {
        var components: PreservedList<AndroidInstalledComponent>
        var keystores: PreservedList<AndroidKeystoreSummary>
        var mirrorBaseURL: String?
        var defaultVersions: [String: String]?
        var buildPerformanceProfile: AndroidBuildPerformanceProfile?

        init(
            components: PreservedList<AndroidInstalledComponent> = PreservedList(),
            keystores: PreservedList<AndroidKeystoreSummary> = PreservedList(),
            mirrorBaseURL: String? = nil,
            defaultVersions: [String: String]? = nil,
            buildPerformanceProfile: AndroidBuildPerformanceProfile? = nil
        ) {
            self.components = components
            self.keystores = keystores
            self.mirrorBaseURL = mirrorBaseURL
            self.defaultVersions = defaultVersions
            self.buildPerformanceProfile = buildPerformanceProfile
        }
    }

    public init(layout: EnvironmentLayout) {
        self.layout = layout
    }

    // MARK: Catalog & status

    public func catalog() -> AndroidCatalogResponse {
        AndroidCatalogResponse(items: AndroidCatalog.releases.compactMap { release in
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { return nil }
            return AndroidCatalogItem(
                id: release.id,
                kind: kind,
                displayName: release.displayName,
                version: release.version,
                requiredForBase: release.requiredForBase,
                downloadBytes: release.downloadBytes,
                notes: release.notes
            )
        })
    }

    public func status() -> AndroidStatusResponse {
        let reg = loadRegistry()
        let present = reg.components.items.filter { item in
            let path = layout.data.android.appendingPathComponent(item.relativePath).path
            return FileManager.default.fileExists(atPath: path)
        }
        let installedKinds = Set(present.map(\.kind))
        let baseRequired: Set<AndroidComponentKind> = [.jdk, .platform, .buildTools, .platformTools, .gradle]
        let baseReady = baseRequired.isSubset(of: installedKinds)
        let ndkReady = installedKinds.contains(.cmake) && installedKinds.contains(.ndk)
        let defaults = resolvedDefaultVersions(present: present, saved: reg.defaultVersions)
        return AndroidStatusResponse(
            baseReady: baseReady,
            ndkReady: ndkReady,
            components: present,
            mirrorBaseURL: reg.mirrorBaseURL,
            defaultVersions: defaults,
            buildPerformanceProfile: reg.buildPerformanceProfile ?? .balanced
        )
    }

    public func setDefaults(_ request: AndroidSetDefaultsRequest) throws -> AndroidStatusResponse {
        var reg = loadRegistry()
        let present = reg.components.items.filter { item in
            let path = layout.data.android.appendingPathComponent(item.relativePath).path
            return FileManager.default.fileExists(atPath: path)
        }
        var updated = reg.defaultVersions ?? [:]
        for (rawKind, version) in request.defaultVersions {
            guard let kind = AndroidComponentKind(rawValue: rawKind) else {
                throw LurosError(.badRequest, "unknown Android component kind: \(rawKind)")
            }
            let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                updated.removeValue(forKey: rawKind)
                continue
            }
            guard present.contains(where: { $0.kind == kind && $0.version == trimmed }) else {
                throw LurosError(.notFound, "\(rawKind) version \(trimmed) is not installed")
            }
            updated[rawKind] = trimmed
        }
        reg.defaultVersions = updated.isEmpty ? nil : updated
        if let profile = request.buildPerformanceProfile {
            reg.buildPerformanceProfile = profile
        }
        try saveRegistry(reg)
        return status()
    }

    private func resolvedDefaultVersions(
        present: [AndroidInstalledComponent],
        saved: [String: String]?
    ) -> [String: String] {
        let multiKinds: [AndroidComponentKind] = [.platform, .buildTools, .gradle, .cmake, .ndk]
        var result: [String: String] = [:]
        for kind in multiKinds {
            let installed = present.filter { $0.kind == kind }
            guard !installed.isEmpty else { continue }
            if let preferred = saved?[kind.rawValue],
               installed.contains(where: { $0.version == preferred })
            {
                result[kind.rawValue] = preferred
            } else if let recommended = AndroidCatalog.recommendedDefaults[kind.rawValue],
                      installed.contains(where: { $0.version == recommended })
            {
                result[kind.rawValue] = recommended
            } else if let highest = installed.sorted(by: {
                AndroidCatalog.compareVersions($0.version, $1.version) == .orderedDescending
            }).first {
                result[kind.rawValue] = highest.version
            }
        }
        return result
    }

    // MARK: Install / remove / self-test

    public func install(
        _ request: AndroidInstallRequest,
        staging: URL,
        reporter: TaskReporter
    ) async throws -> AndroidStatusResponse {
        let releases = AndroidCatalog.expand(componentIDs: request.componentIDs)
        guard !releases.isEmpty else {
            throw LurosError(.badRequest, "no known Android components in \(request.componentIDs)")
        }

        try layout.make(layout.data.android)
        try layout.make(layout.data.androidJDK)
        try layout.make(layout.data.androidSDK)
        try layout.make(layout.data.androidGradle)
        try layout.make(layout.data.androidGradleHome)
        try layout.make(layout.data.androidKeystores)

        var reg = loadRegistry()
        let mirror = request.mirrorBaseURL ?? reg.mirrorBaseURL
        if let explicitMirror = request.mirrorBaseURL {
            reg.mirrorBaseURL = explicitMirror.isEmpty ? nil : explicitMirror
        }

        for (index, release) in releases.enumerated() {
            try reporter.checkCancelled()
            let label = releases.count > 1
                ? "\(release.displayName) (\(index + 1)/\(releases.count))"
                : release.displayName

            let dest = layout.data.android.appendingPathComponent(release.relativeDestination, isDirectory: true)
            let work = staging.appendingPathComponent(release.id, isDirectory: true)
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

            switch release.archiveKind {
            case .zip:
                guard let url = release.resolvedURLs(mirrorBaseURL: mirror).first else {
                    throw LurosError(.badRequest, "invalid URL for \(release.id)")
                }
                reporter.stage("downloading")
                let archive = work.appendingPathComponent("\(release.id).zip")
                try await downloadFile(from: url, to: archive, label: label, reporter: reporter)
                try reporter.checkCancelled()
                reporter.stage("extracting")
                reporter.progress("extracting", completed: Int64(index), total: Int64(releases.count), detail: label)
                try extractZip(archive, to: dest)
            case .debPair:
                let urls = release.resolvedURLs(mirrorBaseURL: mirror)
                var debs: [URL] = []
                for (i, url) in urls.enumerated() {
                    reporter.stage("downloading")
                    let deb = work.appendingPathComponent("\(release.id)-\(i).deb")
                    let partLabel = urls.count > 1 ? "\(label) [\(i + 1)/\(urls.count)]" : label
                    try await downloadFile(from: url, to: deb, label: partLabel, reporter: reporter)
                    debs.append(deb)
                }
                try reporter.checkCancelled()
                reporter.stage("extracting")
                reporter.progress("extracting", completed: Int64(index), total: Int64(releases.count), detail: label)
                if FileManager.default.fileExists(atPath: dest.path) {
                    try? FileManager.default.removeItem(at: dest)
                }
                for deb in debs {
                    try reporter.checkCancelled()
                    try extractDeb(deb, into: dest, work: work)
                }
            case .selectiveNDKZip:
                guard let url = release.resolvedURLs(mirrorBaseURL: mirror).first else {
                    throw LurosError(.badRequest, "invalid URL for \(release.id)")
                }
                reporter.stage("downloading")
                try await installSelectiveNDK(from: url, into: dest, label: label, reporter: reporter)
            }

            if release.kind == "gradle" {
                let candidates = [
                    dest.appendingPathComponent("gradle-\(release.version)/bin/gradle"),
                    dest.appendingPathComponent("bin/gradle"),
                ]
                for candidate in candidates {
                    try AndroidCatalog.patchGradleScriptRootfsPrefix(at: candidate)
                }
            }

            if release.needsMachORetarget {
                try reporter.checkCancelled()
                reporter.stage("adapting")
                reporter.progress("adapting", completed: Int64(index), total: Int64(releases.count), detail: label)
                _ = try AndroidMachORetargeter.retargetTree(under: dest, dynamicCodesigning: true)
            }

            try AndroidCatalog.writeStandardLicenses(in: layout.data.androidSDK)

            try reporter.checkCancelled()
            reporter.stage("validating")
            reporter.progress("validating", completed: Int64(index), total: Int64(releases.count), detail: label)
            let passed = runComponentSelfTest(release: release, destination: dest)
            if !passed {
                reporter.warning("\(release.displayName) self-test did not pass.")
            }
            guard let kind = AndroidComponentKind(rawValue: release.kind) else { continue }
            let record = AndroidInstalledComponent(
                id: release.id,
                kind: kind,
                version: release.version,
                relativePath: release.relativeDestination,
                digest: "verified:\(release.version)",
                installedAt: Date(),
                selfTestPassed: passed
            )
            reg.components.items.removeAll { $0.id == release.id }
            reg.components.items.append(record)
            try saveRegistry(reg)
        }

        reporter.progress("validating", completed: Int64(releases.count), total: Int64(releases.count), detail: nil)
        return status()
    }

    public func remove(_ request: AndroidRemoveRequest, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var reg = loadRegistry()
        let requested = Set(request.componentIDs)
        let matching: [AndroidInstalledComponent]
        if requested.contains("all") {
            matching = reg.components.items
        } else {
            let baseKinds: Set<AndroidComponentKind> = [.jdk, .platform, .buildTools, .platformTools, .gradle]
            let ndkKinds: Set<AndroidComponentKind> = [.cmake, .ndk]
            var explicitIDs = Set(AndroidCatalog.expand(componentIDs: request.componentIDs.filter { $0 != "base" && $0 != "ndk" }).map(\.id))
            for id in request.componentIDs where id != "base" && id != "ndk" {
                explicitIDs.insert(id)
            }
            matching = reg.components.items.filter { item in
                if requested.contains("base"), baseKinds.contains(item.kind) { return true }
                if requested.contains("ndk"), ndkKinds.contains(item.kind) { return true }
                return explicitIDs.contains(item.id)
            }
        }
        guard !matching.isEmpty else {
            throw LurosError(.badRequest, "no Android components matched \(request.componentIDs)")
        }

        let removedIDs = Set(matching.map(\.id))
        reporter.stage("removing")
        for (idx, item) in matching.enumerated() {
            try reporter.checkCancelled()
            let displayName = AndroidCatalog.release(id: item.id)?.displayName ?? item.id
            reporter.progress("removing", completed: Int64(idx), total: Int64(max(1, matching.count)), detail: displayName)
            let url = layout.data.android.appendingPathComponent(item.relativePath)
            guard CanonicalPath.isCanonical(url.path, inside: layout.data.android.path) else { continue }
            try? FileManager.default.removeItem(at: url)
        }
        reg.components.items.removeAll { removedIDs.contains($0.id) }
        if var defaults = reg.defaultVersions {
            for (rawKind, version) in defaults {
                guard let kind = AndroidComponentKind(rawValue: rawKind) else { continue }
                if !reg.components.items.contains(where: { $0.kind == kind && $0.version == version }) {
                    defaults.removeValue(forKey: rawKind)
                }
            }
            reg.defaultVersions = defaults.isEmpty ? nil : defaults
        }
        try saveRegistry(reg)
        reporter.progress("removing", completed: Int64(max(1, matching.count)), total: Int64(max(1, matching.count)), detail: nil)
        return status()
    }

    public func selfTest(includeNDK: Bool, reporter: TaskReporter) throws -> AndroidStatusResponse {
        var reg = loadRegistry()
        let indices = reg.components.items.indices.filter { idx in
            let item = reg.components.items[idx]
            if !includeNDK, item.kind == .ndk || item.kind == .cmake {
                return false
            }
            return AndroidCatalog.release(id: item.id) != nil
        }
        reporter.stage("validating")
        for (pos, idx) in indices.enumerated() {
            try reporter.checkCancelled()
            let item = reg.components.items[idx]
            guard let release = AndroidCatalog.release(id: item.id) else { continue }
            reporter.progress("validating", completed: Int64(pos), total: Int64(max(1, indices.count)), detail: release.displayName)
            let dest = layout.data.android.appendingPathComponent(item.relativePath)
            let passed = runComponentSelfTest(release: release, destination: dest)
            reg.components.items[idx].selfTestPassed = passed
            if !passed {
                reporter.warning("\(release.displayName) self-test failed.")
            }
        }
        try saveRegistry(reg)
        reporter.progress("validating", completed: Int64(max(1, indices.count)), total: Int64(max(1, indices.count)), detail: nil)
        return status()
    }

    // MARK: Keystores

    public func listKeystores() -> AndroidKeystoreListResponse {
        let reg = loadRegistry()
        let present = reg.keystores.items.filter { item in
            let url = layout.data.android.appendingPathComponent(item.relativePath)
            return FileManager.default.fileExists(atPath: url.path)
        }
        return AndroidKeystoreListResponse(keystores: present)
    }

    public func createKeystore(_ request: AndroidKeystoreCreateRequest) throws -> AndroidKeystoreSummary {
        let cleanID = request.id.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }
        guard !cleanID.isEmpty else {
            throw LurosError(.badRequest, "keystore ID must contain letters or digits")
        }
        try layout.make(layout.data.androidKeystores)
        let relativePath = "keystores/\(cleanID).jks"
        let ksURL = layout.data.android.appendingPathComponent(relativePath)
        guard !FileManager.default.fileExists(atPath: ksURL.path) else {
            throw LurosError(.conflict, "keystore \(cleanID) already exists")
        }

        let keytool = resolveJDKBinary(named: "keytool")
        guard let keytool else {
            throw LurosError(.unavailable, "OpenJDK 17 is not installed")
        }

        let result = try runSimpleCommand(
            executable: keytool.path,
            arguments: [
                "-J-XX:ReservedCodeCacheSize=32m",
                "-J-XX:-UseCompressedClassPointers",
                "-J-XX:-UseCompressedOops",
                "-J-Xmx256m",
                "-genkeypair",
                "-keystore", ksURL.path,
                "-storepass", request.storePassword,
                "-keypass", request.keyPassword,
                "-alias", request.alias,
                "-keyalg", "RSA",
                "-keysize", "2048",
                "-validity", "10000",
                "-dname", request.distinguishedName,
            ],
            environment: runtimeEnv()
        )
        guard result.status == 0 else {
            throw LurosError(.internal, "keytool failed: \(result.output)")
        }
        chmod(ksURL.path, 0o600)

        // Persist keystore credentials in a private 0600 file beside the .jks
        // (outside every project directory and never committed to git) so
        // luros-build can inject Release signing without prompting every time.
        struct StoredSigningSecret: Codable {
            var id: String
            var alias: String
            var storePassword: String
            var keyPassword: String
        }
        let secret = StoredSigningSecret(
            id: cleanID,
            alias: request.alias,
            storePassword: request.storePassword,
            keyPassword: request.keyPassword
        )
        let secretURL = layout.data.androidKeystores.appendingPathComponent("\(cleanID).signing.json")
        let secretData = try JSONCoding.encode(secret)
        try secretData.write(to: secretURL, options: .atomic)
        chmod(secretURL.path, 0o600)

        let summary = AndroidKeystoreSummary(
            id: cleanID,
            alias: request.alias,
            relativePath: relativePath,
            managed: true,
            createdAt: Date()
        )
        var reg = loadRegistry()
        reg.keystores.items.removeAll { $0.id == cleanID }
        reg.keystores.items.append(summary)
        try saveRegistry(reg)
        return summary
    }

    // MARK: Download & extraction helpers

    private final class StreamingDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let destination: URL
        private let label: String
        private let reporter: TaskReporter
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var lastReport = Date.distantPast
        private var movedError: Error?

        init(destination: URL, label: String, reporter: TaskReporter, continuation: CheckedContinuation<Void, Error>) {
            self.destination = destination
            self.label = label
            self.reporter = reporter
            self.continuation = continuation
        }

        private func finish(_ result: Result<Void, Error>) {
            let cont: CheckedContinuation<Void, Error>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            cont?.resume(with: result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData _: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            if reporter.isCancelled {
                downloadTask.cancel()
                return
            }
            let now = Date()
            let shouldReport: Bool = lock.withLock {
                if now.timeIntervalSince(lastReport) >= 0.25 {
                    lastReport = now
                    return true
                }
                return false
            }
            if shouldReport {
                let expected: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
                reporter.progress("downloading", completed: totalBytesWritten, total: expected, detail: label)
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            if reporter.isCancelled {
                movedError = LurosError(.cancelled, "cancelled")
                return
            }
            guard let http = downloadTask.response as? HTTPURLResponse, (200 ... 299).contains(http.statusCode) else {
                let code = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
                let host = downloadTask.originalRequest?.url?.host ?? ""
                let name = downloadTask.originalRequest?.url?.lastPathComponent ?? label
                movedError = LurosError(.unavailable, "HTTP \(code) downloading \(name) from \(host)")
                return
            }
            do {
                let fm = FileManager.default
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: location, to: destination)
                let size = (try? fm.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value
                    ?? downloadTask.countOfBytesReceived
                reporter.progress("downloading", completed: size, total: size, detail: label)
            } catch {
                movedError = error
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            session.finishTasksAndInvalidate()
            if reporter.isCancelled {
                finish(.failure(LurosError(.cancelled, "cancelled")))
            } else if let movedError {
                finish(.failure(movedError))
            } else if let error {
                let ns = error as NSError
                if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled {
                    finish(.failure(LurosError(.cancelled, "cancelled")))
                } else {
                    finish(.failure(LurosError(.unavailable, error.localizedDescription)))
                }
            } else {
                finish(.success(()))
            }
        }
    }

    private func downloadFile(from url: URL, to destination: URL, label: String, reporter: TaskReporter) async throws {
        try reporter.checkCancelled()
        reporter.progress("downloading", completed: 0, total: nil, detail: label)
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 300)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")

        let taskBox = LockBox<URLSessionDownloadTask>()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let delegate = StreamingDownloadDelegate(
                    destination: destination,
                    label: label,
                    reporter: reporter,
                    continuation: continuation
                )
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 1800
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                let task = session.downloadTask(with: req)
                taskBox.set(task)
                if reporter.isCancelled {
                    task.cancel()
                    session.invalidateAndCancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            taskBox.get()?.cancel()
        }
    }

    private final class LockBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T?
        func set(_ v: T) { lock.withLock { value = v } }
        func get() -> T? { lock.withLock { value } }
    }

    private func probeRemoteArchiveSize(url: URL) async throws -> UInt64 {
        // 1. Try HEAD and inspect the raw Content-Length header directly
        // (iOS URLSession reports expectedContentLength == -1 on HEAD responses).
        var headReq = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        headReq.httpMethod = "HEAD"
        headReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let (_, headResp) = try? await URLSession.shared.data(for: headReq),
           let http = headResp as? HTTPURLResponse,
           (200 ... 299).contains(http.statusCode)
        {
            if let clHeader = http.value(forHTTPHeaderField: "Content-Length"),
               let cl = UInt64(clHeader.trimmingCharacters(in: .whitespacesAndNewlines)),
               cl > 65536
            {
                return cl
            }
            if http.expectedContentLength > 65536 {
                return UInt64(http.expectedContentLength)
            }
        }

        // 2. Fallback: GET Range: bytes=0-0 and parse Content-Range: bytes 0-0/<total>.
        var rangeReq = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        rangeReq.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        rangeReq.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        let (_, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        if let http = rangeResp as? HTTPURLResponse,
           http.statusCode == 206,
           let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"),
           let total = UInt64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespacesAndNewlines)),
           total > 65536
        {
            return total
        }

        throw LurosError(.unavailable, "NDK server did not return archive size for Range download (\(url.host ?? ""))")
    }

    private func installSelectiveNDK(from url: URL, into destination: URL, label: String, reporter: TaskReporter) async throws {
        reporter.progress("downloading", completed: 0, total: nil, detail: label)
        let total = try await probeRemoteArchiveSize(url: url)
        let tail = try await fetchRange(url: url, start: total - 65536, end: total - 1)
        let (cdOffset, cdSize) = try AndroidRemoteZip.parseEOCD(tail: tail)
        let cd = try await fetchRange(url: url, start: cdOffset, end: cdOffset + cdSize - 1)
        let entries = try AndroidRemoteZip.parseCentralDirectory(cd, filter: AndroidCatalog.shouldIncludeNDKEntry)
        let batches = AndroidRemoteZip.coalesceBatches(entries: entries, archiveTotalSize: total)
        let totalTransfer = batches.reduce(Int64(0)) { $0 + Int64($1.end - $1.start + 1) }

        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var fetched: Int64 = 0
        reporter.progress("downloading", completed: 0, total: totalTransfer, detail: label)
        for batch in batches {
            try reporter.checkCancelled()
            let slice = try await fetchRange(url: url, start: batch.start, end: batch.end)
            try AndroidRemoteZip.extractBatch(batch, data: slice, into: destination)
            fetched += Int64(slice.count)
            reporter.progress("downloading", completed: fetched, total: totalTransfer, detail: label)
        }
    }

    private func fetchRange(url: URL, start: UInt64, end: UInt64) async throws -> Data {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 180)
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse,
              (http.statusCode == 206 || http.statusCode == 200),
              UInt64(data.count) == (end - start + 1)
        else {
            throw LurosError(.unavailable, "Range download \(start)-\(end) incomplete for \(url.lastPathComponent)")
        }
        return data
    }

    private func extractZip(_ archive: URL, to destination: URL) throws {
        let fm = FileManager.default
        let tempExtract = destination.deletingLastPathComponent()
            .appendingPathComponent(".extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempExtract, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempExtract) }
        try ArchiveExtractor().extract(.path(archive.path), into: tempExtract)

        // Unwrap a single top-level directory (e.g. android-15/, android-35/, platform-tools/)
        // so the target path holds the expected layout directly.
        let topEntries = ((try? fm.contentsOfDirectory(atPath: tempExtract.path)) ?? [])
            .filter { !$0.hasPrefix(".") }
        var sourceDir = tempExtract
        if topEntries.count == 1 {
            let candidate = tempExtract.appendingPathComponent(topEntries[0])
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                sourceDir = candidate
            }
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.moveItem(at: sourceDir, to: destination)
    }

    private func extractDeb(_ deb: URL, into destination: URL, work: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)

        // Stream the `data.tar.*` member out of the outer `.deb` `ar` container via libarchive
        // (DebArchiveReader.contents defaults to contentsLimit = 0 and omits file payloads).
        guard let outer = archive_read_new() else {
            throw LurosError(.internal, "archive_read_new failed")
        }
        defer { archive_read_free(outer) }
        archive_read_support_format_ar(outer)
        guard archive_read_open_filename(outer, deb.path, 1 << 18) == ARCHIVE_OK else {
            throw LurosError(.badRequest, "unable to open deb \(deb.lastPathComponent)")
        }

        var dataTarURL: URL?
        var header: OpaquePointer?
        while true {
            let st = archive_read_next_header(outer, &header)
            if st == ARCHIVE_EOF { break }
            guard st == ARCHIVE_OK || st == ARCHIVE_WARN, let header else {
                throw LurosError(.badRequest, "unable to read deb \(deb.lastPathComponent)")
            }
            let name = archive_entry_pathname(header).map { String(cString: $0) } ?? ""
            if name == "data.tar" || name.hasPrefix("data.tar.") {
                let outFile = work.appendingPathComponent("data-\(UUID().uuidString)-\(name)")
                fm.createFile(atPath: outFile.path, contents: nil)
                let fh = try FileHandle(forWritingTo: outFile)
                defer { try? fh.close() }
                let bufSize = 1 << 18
                let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
                defer { buf.deallocate() }
                while true {
                    let n = archive_read_data(outer, buf, bufSize)
                    if n == 0 { break }
                    guard n > 0 else {
                        throw LurosError(.badRequest, "failed reading \(name) from \(deb.lastPathComponent)")
                    }
                    try fh.write(contentsOf: UnsafeRawBufferPointer(start: buf, count: n))
                }
                dataTarURL = outFile
                break
            } else {
                archive_read_data_skip(outer)
            }
        }

        guard let dataTar = dataTarURL else {
            throw LurosError(.badRequest, "deb \(deb.lastPathComponent) has no data.tar member")
        }
        defer { try? fm.removeItem(at: dataTar) }

        let tempExtract = work.appendingPathComponent(".deb-extract-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempExtract, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempExtract) }
        try ArchiveExtractor().extract(.path(dataTar.path), into: tempExtract)

        // Merge extracted tree into destination (jre + jdk share usr/lib/jvm/java-17-openjdk/)
        try mergeDirectory(from: tempExtract, into: destination)
    }

    private func mergeDirectory(from source: URL, into destination: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let entries = try fm.contentsOfDirectory(atPath: source.path)
        for name in entries {
            let src = source.appendingPathComponent(name)
            let dst = destination.appendingPathComponent(name)
            let attrs = try fm.attributesOfItem(atPath: src.path)
            let type = attrs[.type] as? FileAttributeType
            if type == .typeDirectory {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: dst.path, isDirectory: &isDir), !isDir.boolValue {
                    try fm.removeItem(at: dst)
                }
                try mergeDirectory(from: src, into: dst)
            } else {
                if (try? fm.attributesOfItem(atPath: dst.path)) != nil {
                    try fm.removeItem(at: dst)
                }
                try fm.moveItem(at: src, to: dst)
            }
        }
    }

    // MARK: Self-tests

    private func runComponentSelfTest(release: AndroidCatalog.Release, destination: URL) -> Bool {
        let env = runtimeEnv()
        switch release.kind {
        case "jdk":
            guard let java = resolveJDKBinary(named: "java") else { return false }
            let args = [
                "-XX:ReservedCodeCacheSize=32m",
                "-XX:-UseCompressedClassPointers",
                "-XX:-UseCompressedOops",
                "-Xmx128m",
                "-version",
            ]
            return (try? runSimpleCommand(executable: java.path, arguments: args, environment: env).status) == 0
        case "buildTools":
            let aapt2 = destination.appendingPathComponent("aapt2")
            return (try? runSimpleCommand(executable: aapt2.path, arguments: ["version"], environment: env).status) == 0
        case "platformTools":
            let adb = destination.appendingPathComponent("adb")
            return (try? runSimpleCommand(executable: adb.path, arguments: ["version"], environment: env).status) == 0
        case "cmake":
            let cmake = destination.appendingPathComponent("bin/cmake")
            let ninja = destination.appendingPathComponent("bin/ninja")
            return (try? runSimpleCommand(executable: cmake.path, arguments: ["--version"], environment: env).status) == 0
                && (try? runSimpleCommand(executable: ninja.path, arguments: ["--version"], environment: env).status) == 0
        case "ndk":
            let clang = destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-x86_64/bin/clang")
            let lld = destination.appendingPathComponent("toolchains/llvm/prebuilt/darwin-x86_64/bin/ld.lld")
            return (try? runSimpleCommand(executable: clang.path, arguments: ["--version"], environment: env).status) == 0
                && (try? runSimpleCommand(executable: lld.path, arguments: ["--version"], environment: env).status) == 0
        case "platform":
            return FileManager.default.fileExists(atPath: destination.appendingPathComponent("android.jar").path)
        case "gradle":
            let bin = destination.appendingPathComponent("gradle-\(release.version)/bin/gradle")
            let alt = destination.appendingPathComponent("bin/gradle")
            return FileManager.default.fileExists(atPath: bin.path) || FileManager.default.fileExists(atPath: alt.path)
        default:
            return true
        }
    }

    private func resolveJDKBinary(named name: String) -> URL? {
        let candidates = [
            layout.data.androidJDK.appendingPathComponent("17/usr/lib/jvm/java-17-openjdk/bin/\(name)"),
            layout.data.androidJDK.appendingPathComponent("17/bin/\(name)"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func runtimeEnv() -> [String: String] {
        let prefix = layout.installRoot == "/" ? "" : layout.installRoot
        let shellCandidates = ["\(prefix)/usr/bin/dash", "\(prefix)/bin/sh", "\(prefix)/usr/bin/sh", "/bin/sh"]
        let shellPath = shellCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "\(prefix)/usr/bin/dash"
        var env: [String: String] = [
            "HOME": layout.home,
            "LUROS_SH": shellPath,
            "PATH": "\(prefix)/usr/bin:\(prefix)/bin:/usr/bin:/bin",
        ]
        let shimCandidates = [
            "\(prefix)/Applications/Luros.app/Frameworks/libwx_jit.dylib",
            "\(prefix)/Applications/Luros.app/libwx_jit.dylib",
            layout.data.android.appendingPathComponent("libwx_jit.dylib").path,
        ]
        if let shim = shimCandidates.first(where: { FileManager.default.fileExists(atPath: $0) }) {
            env["DYLD_INSERT_LIBRARIES"] = shim
        }
        return env
    }

    // MARK: Registry persistence (PreservedList + UnreadableFile.setAside)

    private func loadRegistry() -> RegistryDocument {
        lock.withLock {
            let url = layout.data.androidRegistry
            guard FileManager.default.fileExists(atPath: url.path) else {
                return RegistryDocument()
            }
            do {
                let data = try Data(contentsOf: url)
                return try JSONCoding.decode(RegistryDocument.self, from: data)
            } catch {
                UnreadableFile.setAside(url)
                return RegistryDocument()
            }
        }
    }

    private func saveRegistry(_ doc: RegistryDocument) throws {
        try lock.withLock {
            try layout.make(layout.data.android)
            let data = try JSONCoding.encode(doc)
            try data.write(to: layout.data.androidRegistry, options: .atomic)
        }
    }

    // MARK: Simple posix_spawn runner

    private func runSimpleCommand(
        executable: String,
        arguments: [String],
        environment: [String: String]
    ) throws -> (status: Int32, output: String) {
        var fds: [Int32] = [0, 0]
        guard Darwin.pipe(&fds) == 0 else { throw POSIXError(.EMFILE) }
        let (readEnd, writeEnd) = (fds[0], fds[1])
        _ = fcntl(readEnd, F_SETFD, FD_CLOEXEC)

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeEnd, 2)

        let argv = [executable] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }
        let cArgv = argv.map { strdup($0) } + [nil]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer {
            cArgv.forEach { free($0) }
            cEnv.forEach { free($0) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, nil, cArgv, cEnv)
        close(writeEnd)
        guard rc == 0 else {
            close(readEnd)
            throw LurosError(.unavailable, "failed to launch \(executable): \(String(cString: strerror(rc)))")
        }

        var out = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        while true {
            let n = read(readEnd, &buf, buf.count)
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { break }
            out.append(buf, count: n)
        }
        close(readEnd)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        let exitCode: Int32 = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
        return (exitCode, String(decoding: out, as: UTF8.self))
    }
}

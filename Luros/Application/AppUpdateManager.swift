import CryptoKit
import Darwin
import Foundation
import LurosCore
import LurosProtocol

enum AppUpdateCheckResult: Sendable, Equatable {
    case upToDate(String)
    case available(AppUpdateRelease)
    case failed(String)
}

enum AppUpdateInstallStage: Sendable, Equatable {
    case installing(String?)
    case restartingService
    case relaunching
}

enum AppUpdateInstallOutcome: Sendable, Equatable {
    case needsActiveTaskConfirmation(activeTasks: Int)
    case relaunching
}

enum AppUpdateError: LocalizedError {
    case untrustedURL
    case downloadFailed(String)
    case integrityMismatch
    case cancelled
    case installFailed(String)

    var errorDescription: String? {
        switch self {
        case .untrustedURL:
            String(localized: "The download URL is not from a trusted Luros release host.")
        case let .downloadFailed(message):
            message
        case .integrityMismatch:
            String(localized: "The downloaded package failed SHA-256 verification and was removed.")
        case .cancelled:
            String(localized: "Download cancelled.")
        case let .installFailed(message):
            message
        }
    }
}

/// Coordinates checking for updates, downloading and SHA-256-verifying `.deb`
/// packages, running privileged in-app installation through `lurosd`,
/// suppressing `ExecutableWatch` mid-install, and triggering seamless relaunch.
@MainActor
final class AppUpdateManager {
    static let shared = AppUpdateManager()

    private(set) var isUpdating = false
    private var suppressedExecutableWatch = false
    var onDeferredExecutableWatchAlert: (() -> Void)?

    private var activeDownload: PackageDownloadSession?

    private init() {}

    var isDevelopmentBuild: Bool {
        Bundle.main.bundleIdentifier != AppUpdateFeed.packageID
    }

    var currentVersionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    var currentVersion: SemanticVersion? {
        SemanticVersion(currentVersionString)
    }

    var currentArchitecture: String {
        AppUpdateFeed.architecture(forPath: Bundle.main.bundlePath)
    }

    /// Suppresses `ExecutableWatch`'s generic alert while an in-app update is
    /// replacing the executable so the user does not quit mid-`postinst`.
    func shouldSuppressExecutableWatchAlert() -> Bool {
        guard isUpdating else { return false }
        suppressedExecutableWatch = true
        return true
    }

    private func finishUpdateAttempt(succeeded: Bool) {
        isUpdating = false
        if !succeeded, suppressedExecutableWatch {
            suppressedExecutableWatch = false
            onDeferredExecutableWatchAlert?()
        }
    }

    // MARK: - Check

    func checkForUpdates() async -> AppUpdateCheckResult {
        let arch = currentArchitecture
        let session = Self.makeSession()
        defer { session.finishTasksAndInvalidate() }

        var release: AppUpdateRelease?
        var lastError: String?

        // 1. Primary: GitHub Pages APT repository (Release -> SHA256 -> Packages).
        do {
            if let pagesRelease = try await fetchFromPages(session: session, architecture: arch) {
                release = pagesRelease
            }
        } catch {
            lastError = error.localizedDescription
        }

        // 2. Fallback: GitHub Releases API (/releases/latest + SHA256SUMS).
        if release == nil {
            do {
                if let ghRelease = try await fetchFromGitHubReleases(session: session, architecture: arch) {
                    release = ghRelease
                }
            } catch {
                lastError = lastError ?? error.localizedDescription
            }
        }

        guard let found = release else {
            if let lastError {
                return .failed(lastError)
            }
            return .upToDate(currentVersionString)
        }

        guard let current = currentVersion else {
            return .available(found)
        }
        guard found.version > current else {
            return .upToDate(current.description)
        }
        return .available(found)
    }

    private func fetchFromPages(session: URLSession, architecture: String) async throws -> AppUpdateRelease? {
        let releaseData = try await fetchData(from: AppUpdateFeed.pagesReleaseURL, session: session)
        let releaseText = String(decoding: releaseData, as: UTF8.self)
        let packagesData = try await fetchData(from: AppUpdateFeed.pagesPackagesURL, session: session)
        guard AppUpdateFeed.verifyPackagesData(packagesData, againstReleaseText: releaseText) else {
            throw AppUpdateError.downloadFailed(String(localized: "Repository index verification failed."))
        }
        let packagesText = String(decoding: packagesData, as: UTF8.self)
        guard var parsed = AppUpdateFeed.parsePagesPackages(packagesText, architecture: architecture) else {
            return nil
        }

        if let depictionData = try? await fetchData(from: AppUpdateFeed.pagesDepictionURL, session: session),
           let changelog = AppUpdateFeed.parseDepictionChangelog(data: depictionData, version: parsed.version.description)
        {
            parsed.releaseNotes = changelog
        } else if let rawNotesURL = URL(string: "\(parsed.version).md", relativeTo: AppUpdateFeed.releaseNotesRawBaseURL)?.absoluteURL,
                  let notesData = try? await fetchData(from: rawNotesURL, session: session)
        {
            let text = String(decoding: notesData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                parsed.releaseNotes = text
            }
        }
        return parsed
    }

    private func fetchFromGitHubReleases(session: URLSession, architecture: String) async throws -> AppUpdateRelease? {
        var request = URLRequest(url: AppUpdateFeed.githubLatestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AppUpdateError.downloadFailed(String(localized: "Update server returned status \(code)."))
        }

        let initial = AppUpdateFeed.parseGitHubRelease(releaseJSON: data, sha256SumsText: nil, architecture: architecture)
        guard let sumsURL = initial.sha256SumsURL else {
            return nil
        }
        let sumsData = try await fetchData(from: sumsURL, session: session)
        let sumsText = String(decoding: sumsData, as: UTF8.self)
        return AppUpdateFeed.parseGitHubRelease(releaseJSON: data, sha256SumsText: sumsText, architecture: architecture).release
    }

    private func fetchData(from url: URL, session: URLSession) async throws -> Data {
        let (data, response) = try await session.data(from: url)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw AppUpdateError.downloadFailed(String(localized: "Request failed with status \(code)."))
        }
        return data
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 120
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }

    // MARK: - Backend & Download

    func isPrivilegedBackendAvailable() async -> Bool {
        (try? await LurosService.app.hello()) != nil
    }

    func cancelDownload() {
        activeDownload?.cancel()
        activeDownload = nil
    }

    func downloadPackage(
        _ release: AppUpdateRelease,
        onProgress: @MainActor @escaping (Double) -> Void
    ) async throws -> URL {
        guard AppUpdateFeed.isAllowedDownloadURL(release.downloadURL) else {
            throw AppUpdateError.untrustedURL
        }

        let updatesDir = DataFolder.app.root.appendingPathComponent("Updates", isDirectory: true)
        try FileManager.default.createDirectory(at: updatesDir, withIntermediateDirectories: true)
        cleanupOldPackages(in: updatesDir)

        let destination = updatesDir.appendingPathComponent(
            "\(AppUpdateFeed.packageID)_\(release.version)_\(release.architecture).deb"
        )
        try? FileManager.default.removeItem(at: destination)

        let downloader = PackageDownloadSession(onProgress: onProgress)
        activeDownload = downloader
        defer {
            if activeDownload === downloader {
                activeDownload = nil
            }
        }

        let tempURL = try await downloader.download(from: release.downloadURL)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let digest = try Self.streamSHA256Hex(of: tempURL)
        guard digest == release.sha256 else {
            throw AppUpdateError.integrityMismatch
        }

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tempURL, to: destination)
        return destination
    }

    private func cleanupOldPackages(in directory: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for entry in entries where entry.pathExtension == "deb" {
            try? FileManager.default.removeItem(at: entry)
        }
    }

    private static func streamSHA256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 64 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Privileged Self-Update & Relaunch

    func installDownloadedPackage(
        _ release: AppUpdateRelease,
        localURL: URL,
        forceInterruptActiveTasks: Bool,
        onStage: @MainActor @escaping (AppUpdateInstallStage) -> Void
    ) async throws -> AppUpdateInstallOutcome {
        let relativePath = "Updates/\(localURL.lastPathComponent)"
        isUpdating = true

        let startResponse: SelfUpdateResponse
        do {
            startResponse = try await LurosService.app.selfUpdate(
                relativePath: relativePath,
                expectedVersion: release.version.description,
                expectedArchitecture: release.architecture,
                digest: release.sha256,
                forceInterruptActiveTasks: forceInterruptActiveTasks
            )
        } catch {
            finishUpdateAttempt(succeeded: false)
            throw AppUpdateError.installFailed(error.localizedDescription)
        }

        if !startResponse.started, startResponse.activeTasks > 0 {
            isUpdating = false
            return .needsActiveTaskConfirmation(activeTasks: startResponse.activeTasks)
        }
        guard let txID = startResponse.transactionID, !txID.isEmpty else {
            finishUpdateAttempt(succeeded: false)
            throw AppUpdateError.installFailed(String(localized: "The installer did not return a transaction ID."))
        }

        onStage(.installing(nil))
        let deadline = Date().addingTimeInterval(120)
        while Date() < deadline {
            do {
                let status = try await LurosService.app.selfUpdateStatus(
                    transactionID: txID,
                    expectedVersion: release.version.description
                )
                switch status.state {
                case .running:
                    onStage(.installing(status.step))
                case .succeeded:
                    try? FileManager.default.removeItem(at: localURL)
                    onStage(.relaunching)
                    try? await LurosService.app.relaunchApp(oldPID: getpid())
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    finishUpdateAttempt(succeeded: true)
                    QuietExit.run()
                    return .relaunching
                case .failed:
                    finishUpdateAttempt(succeeded: false)
                    throw AppUpdateError.installFailed(
                        status.failureText ?? String(localized: "Package installation failed.")
                    )
                case .notFound:
                    finishUpdateAttempt(succeeded: false)
                    throw AppUpdateError.installFailed(String(localized: "The installation transaction could not be found."))
                }
            } catch let error as LurosError
                where error.code == .unavailable || error.code == .backendUnavailable || error.code == .timeout
            {
                // postinst restarts lurosd at the end of unpacking; reconnect on the next poll.
                onStage(.restartingService)
            } catch let error as AppUpdateError {
                throw error
            } catch {
                finishUpdateAttempt(succeeded: false)
                throw AppUpdateError.installFailed(error.localizedDescription)
            }

            try? await Task.sleep(nanoseconds: 400_000_000)
        }

        finishUpdateAttempt(succeeded: false)
        throw AppUpdateError.installFailed(String(localized: "Timed out waiting for installation to finish."))
    }
}

private final class PackageDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let onProgress: @MainActor (Double) -> Void
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var cancelled = false

    init(onProgress: @MainActor @escaping (Double) -> Void) {
        self.onProgress = onProgress
        super.init()
    }

    func download(from url: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                if cancelled {
                    continuation.resume(throwing: AppUpdateError.cancelled)
                    return
                }
                self.continuation = continuation
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 600
                config.requestCachePolicy = .reloadIgnoringLocalCacheData
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                self.session = session
                let task = session.downloadTask(with: url)
                self.task = task
                task.resume()
            }
        }
    }

    func cancel() {
        let activeTask: URLSessionDownloadTask? = lock.withLock {
            cancelled = true
            return task
        }
        activeTask?.cancel()
        finish(with: .failure(AppUpdateError.cancelled))
    }

    private func finish(with result: Result<URL, Error>) {
        let (cont, sess): (CheckedContinuation<URL, Error>?, URLSession?) = lock.withLock {
            let c = continuation
            let s = session
            continuation = nil
            session = nil
            task = nil
            return (c, s)
        }
        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let url = request.url, AppUpdateFeed.isAllowedDownloadURL(url) {
            completionHandler(request)
        } else {
            completionHandler(nil)
            finish(with: .failure(AppUpdateError.untrustedURL))
        }
    }

    func urlSession(
        _: URLSession,
        downloadTask _: URLSessionDownloadTask,
        didWriteData _: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        Task { @MainActor [onProgress] in
            onProgress(ratio)
        }
    }

    func urlSession(
        _: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            finish(with: .failure(AppUpdateError.downloadFailed(
                String(localized: "Download failed with HTTP status \(http.statusCode).")
            )))
            return
        }
        let stagingCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("luros-update-\(UUID().uuidString).deb")
        do {
            try? FileManager.default.removeItem(at: stagingCopy)
            try FileManager.default.moveItem(at: location, to: stagingCopy)
            finish(with: .success(stagingCopy))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled {
            finish(with: .failure(AppUpdateError.cancelled))
        } else {
            finish(with: .failure(error))
        }
    }
}

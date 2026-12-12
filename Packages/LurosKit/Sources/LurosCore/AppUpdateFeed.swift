import CryptoKit
import Foundation

/// Strict `major.minor.patch` semantic version used by Luros releases.
public struct SemanticVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int

    public init(major: Int, minor: Int, patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses `<major>.<minor>.<patch>` with an optional single leading `v`/`V`.
    /// Rejects prerelease/build suffixes, signs, and non-ASCII digits.
    public init?(_ raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        guard let major = Self.parseComponent(parts[0]),
              let minor = Self.parseComponent(parts[1]),
              let patch = Self.parseComponent(parts[2])
        else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    private static func parseComponent(_ part: Substring) -> Int? {
        guard !part.isEmpty, part.utf8.allSatisfy({ (48 ... 57).contains($0) }) else {
            return nil
        }
        return Int(part)
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    public var description: String {
        "\(major).\(minor).\(patch)"
    }
}

public enum AppUpdateSource: String, Sendable, Equatable {
    case pages
    case githubReleases
}

public struct AppUpdateRelease: Sendable, Equatable {
    public var version: SemanticVersion
    public var architecture: String
    public var downloadURL: URL
    public var sha256: String
    public var fileSize: Int64?
    public var releaseNotes: String?
    public var releasePageURL: URL
    public var source: AppUpdateSource

    public init(
        version: SemanticVersion,
        architecture: String,
        downloadURL: URL,
        sha256: String,
        fileSize: Int64? = nil,
        releaseNotes: String? = nil,
        releasePageURL: URL,
        source: AppUpdateSource
    ) {
        self.version = version
        self.architecture = architecture
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.fileSize = fileSize
        self.releaseNotes = releaseNotes
        self.releasePageURL = releasePageURL
        self.source = source
    }
}

/// Pure parsing, URL allowlist, and SHA-256 verification for Luros self-updates.
public enum AppUpdateFeed {
    public static let packageID = "com.fluoxetine.luros"
    public static let pagesRepoBaseURL = URL(string: "https://1103945342.github.io/Luros/repo/")!
    public static let pagesReleaseURL = URL(string: "https://1103945342.github.io/Luros/repo/Release")!
    public static let pagesPackagesURL = URL(string: "https://1103945342.github.io/Luros/repo/Packages")!
    public static let pagesDepictionURL = URL(string: "https://1103945342.github.io/Luros/depiction.json")!
    public static let githubLatestReleaseURL = URL(string: "https://api.github.com/repos/1103945342/Luros/releases/latest")!
    public static let releaseNotesRawBaseURL = URL(string: "https://raw.githubusercontent.com/1103945342/Luros/main/Documents/Releases/")!
    public static let allowedDownloadHosts: Set<String> = [
        "1103945342.github.io",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    /// Debian architecture for the jailbreak layout inferred at runtime from `path`.
    public static func architecture(forPath path: String) -> String {
        BootstrapRootPath.containing(path) != nil ? "iphoneos-arm64e" : "iphoneos-arm64"
    }

    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased()
        else { return false }
        return allowedDownloadHosts.contains(host)
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func normalizedSHA256(_ value: String) -> String? {
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("sha256:") {
            text.removeFirst("sha256:".count)
        }
        guard text.count == 64,
              text.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) })
        else { return nil }
        return text
    }

    /// Reads the expected SHA-256 and byte count for `filename` from an APT `Release` file.
    public static func parseReleaseSHA256(
        forFile filename: String,
        inReleaseText text: String
    ) -> (sha256: String, size: Int64)? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var inSHA256 = false
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            if rawLine.first == " " || rawLine.first == "\t" {
                guard inSHA256 else { continue }
                let fields = rawLine.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard fields.count >= 3,
                      String(fields[2]) == filename,
                      let hash = normalizedSHA256(String(fields[0])),
                      let size = Int64(fields[1]),
                      size >= 0
                else { continue }
                return (hash, size)
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else {
                inSHA256 = false
                continue
            }
            inSHA256 = trimmed.lowercased() == "sha256:"
        }
        return nil
    }

    /// Verifies `Packages` bytes against the `SHA256:` entry in `Release`.
    public static func verifyPackagesData(_ data: Data, againstReleaseText releaseText: String) -> Bool {
        guard let expected = parseReleaseSHA256(forFile: "Packages", inReleaseText: releaseText) else {
            return false
        }
        guard Int64(data.count) == expected.size else {
            return false
        }
        return sha256Hex(of: data) == expected.sha256
    }

    /// Parses an APT `Packages` index and returns the newest matching `com.fluoxetine.luros` release.
    public static func parsePagesPackages(
        _ text: String,
        architecture: String,
        repoBaseURL: URL = pagesRepoBaseURL
    ) -> AppUpdateRelease? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var best: AppUpdateRelease?

        for stanza in normalized.components(separatedBy: "\n\n") {
            let fields = parseRFC822Stanza(stanza)
            guard fields["package"] == packageID,
                  fields["architecture"] == architecture,
                  let versionText = fields["version"],
                  let version = SemanticVersion(versionText),
                  let shaRaw = fields["sha256"],
                  let sha256 = normalizedSHA256(shaRaw),
                  let filename = fields["filename"],
                  !filename.isEmpty
            else { continue }

            let cleanRelative = filename.hasPrefix("./") ? String(filename.dropFirst(2)) : filename
            guard let url = URL(string: cleanRelative, relativeTo: repoBaseURL)?.absoluteURL,
                  isAllowedDownloadURL(url)
            else { continue }

            let size = fields["size"].flatMap(Int64.init)
            let releasePage = URL(string: "https://github.com/1103945342/Luros/releases/tag/v\(version)")!
            let candidate = AppUpdateRelease(
                version: version,
                architecture: architecture,
                downloadURL: url,
                sha256: sha256,
                fileSize: size,
                releaseNotes: nil,
                releasePageURL: releasePage,
                source: .pages
            )
            if best == nil || candidate.version > best!.version {
                best = candidate
            }
        }
        return best
    }

    private static func parseRFC822Stanza(_ stanza: String) -> [String: String] {
        var fields: [String: String] = [:]
        for line in stanza.split(separator: "\n", omittingEmptySubsequences: true) {
            if line.first == " " || line.first == "\t" {
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[key] = value
        }
        return fields
    }

    /// Extracts changelog Markdown for `version` from `depiction.json`.
    public static func parseDepictionChangelog(data: Data, version: String) -> String? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tabs = root["tabs"] as? [[String: Any]]
        else { return nil }

        let targetVersion = SemanticVersion(version)?.description ?? version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetVersion.isEmpty else { return nil }

        for tab in tabs {
            guard let views = tab["views"] as? [[String: Any]] else { continue }
            if let found = extractChangelog(from: views, version: targetVersion) {
                return found
            }
        }
        return nil
    }

    private static func extractChangelog(from views: [[String: Any]], version: String) -> String? {
        var matchedHeader = false
        for view in views {
            let viewClass = view["class"] as? String ?? ""
            if viewClass == "DepictionStackView", let nested = view["views"] as? [[String: Any]] {
                if let nestedFound = extractChangelog(from: nested, version: version) {
                    return nestedFound
                }
            }
            if viewClass == "DepictionHeaderView" || viewClass == "DepictionSubheaderView" {
                let title = (view["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if matchesVersionHeader(title, version: version) {
                    matchedHeader = true
                } else if matchedHeader {
                    matchedHeader = false
                }
                continue
            }
            if matchedHeader, viewClass == "DepictionMarkdownView", let markdown = view["markdown"] as? String {
                let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
        }
        return nil
    }

    private static func matchesVersionHeader(_ title: String, version: String) -> Bool {
        let lower = title.lowercased()
        let vTarget = version.lowercased()
        let tokens = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." })
        return tokens.contains { token in
            let s = String(token)
            return s == vTarget || s == "v\(vTarget)"
        }
    }

    /// Parses `sha256sum` output lines (`<64hex>  <filename>` or `<64hex> *<filename>`).
    public static func parseSHA256Sums(_ text: String, filename: String) -> String? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        for line in normalized.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2,
                  let hash = normalizedSHA256(String(parts[0]))
            else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            let base = (name as NSString).lastPathComponent
            if name == filename || base == filename {
                return hash
            }
        }
        return nil
    }

    private struct GitHubReleasePayload: Decodable {
        struct Asset: Decodable {
            var name: String
            var size: Int64?
            var browser_download_url: String
        }

        var tag_name: String
        var draft: Bool
        var prerelease: Bool
        var body: String?
        var html_url: String
        var assets: [Asset]
    }

    /// Parses GitHub's `/releases/latest` JSON and optional `SHA256SUMS` body.
    public static func parseGitHubRelease(
        releaseJSON: Data,
        sha256SumsText: String?,
        architecture: String
    ) -> (release: AppUpdateRelease?, sha256SumsURL: URL?) {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: releaseJSON),
              !payload.draft,
              !payload.prerelease,
              let version = SemanticVersion(payload.tag_name)
        else { return (nil, nil) }

        let expectedDeb = "\(packageID)_\(version)_\(architecture).deb"
        guard let debAsset = payload.assets.first(where: { $0.name == expectedDeb }),
              let debURL = URL(string: debAsset.browser_download_url),
              isAllowedDownloadURL(debURL),
              let sumsAsset = payload.assets.first(where: { $0.name == "SHA256SUMS" }),
              let sumsURL = URL(string: sumsAsset.browser_download_url),
              isAllowedDownloadURL(sumsURL)
        else { return (nil, nil) }

        guard let sha256SumsText else {
            return (nil, sumsURL)
        }
        guard let sha256 = parseSHA256Sums(sha256SumsText, filename: expectedDeb) else {
            return (nil, sumsURL)
        }

        let releasePage = URL(string: payload.html_url)
            ?? URL(string: "https://github.com/1103945342/Luros/releases/tag/v\(version)")!
        let notes = payload.body?.trimmingCharacters(in: .whitespacesAndNewlines)
        let release = AppUpdateRelease(
            version: version,
            architecture: architecture,
            downloadURL: debURL,
            sha256: sha256,
            fileSize: debAsset.size,
            releaseNotes: notes?.isEmpty == true ? nil : notes,
            releasePageURL: releasePage,
            source: .githubReleases
        )
        return (release, sumsURL)
    }
}

@testable import LurosCore
import Foundation
import XCTest

final class AppUpdateFeedTests: XCTestCase {
    func testSemanticVersionParsingAndComparison() {
        XCTAssertEqual(SemanticVersion("1.0.9"), SemanticVersion(major: 1, minor: 0, patch: 9))
        XCTAssertEqual(SemanticVersion("v1.2.10"), SemanticVersion(major: 1, minor: 2, patch: 10))
        XCTAssertEqual(SemanticVersion(" V2.0.0 \n"), SemanticVersion(major: 2, minor: 0, patch: 0))

        XCTAssertNil(SemanticVersion("1.0"))
        XCTAssertNil(SemanticVersion("1.0.9-beta.1"))
        XCTAssertNil(SemanticVersion("1.0.9+45"))
        XCTAssertNil(SemanticVersion("vv1.0.9"))
        XCTAssertNil(SemanticVersion("-1.0.0"))

        XCTAssertTrue(SemanticVersion("1.0.10")! > SemanticVersion("1.0.9")!)
        XCTAssertTrue(SemanticVersion("1.1.0")! > SemanticVersion("1.0.99")!)
        XCTAssertFalse(SemanticVersion("1.0.9")! > SemanticVersion("1.0.9")!)
    }

    func testArchitectureDetectionUsesRuntimePath() {
        XCTAssertEqual(
            AppUpdateFeed.architecture(forPath: "/private/var/containers/Bundle/Application/.jbroot-F1E6FD3C82204430/Applications/Luros.app"),
            "iphoneos-arm64e"
        )
        XCTAssertEqual(
            AppUpdateFeed.architecture(forPath: "/var/jb/Applications/Luros.app"),
            "iphoneos-arm64"
        )
    }

    func testReleaseAndPackagesVerificationAndParsing() {
        let packagesText = """
        Package: com.fluoxetine.luros
        Version: 1.0.10
        Architecture: iphoneos-arm64
        Filename: debs/com.fluoxetine.luros_1.0.10_iphoneos-arm64.deb
        Size: 123456
        SHA256: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef

        Package: com.fluoxetine.luros
        Version: 1.0.10
        Architecture: iphoneos-arm64e
        Filename: debs/com.fluoxetine.luros_1.0.10_iphoneos-arm64e.deb
        Size: 234567
        SHA256: fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210
        """
        let packagesData = Data(packagesText.utf8)
        let packagesHash = AppUpdateFeed.sha256Hex(of: packagesData)
        let releaseText = """
        Origin: Luros
        Architectures: iphoneos-arm64 iphoneos-arm64e
        SHA256:
         \(packagesHash) \(packagesData.count) Packages
        """

        XCTAssertTrue(AppUpdateFeed.verifyPackagesData(packagesData, againstReleaseText: releaseText))
        XCTAssertFalse(AppUpdateFeed.verifyPackagesData(Data((packagesText + " ").utf8), againstReleaseText: releaseText))

        let arm64e = AppUpdateFeed.parsePagesPackages(packagesText, architecture: "iphoneos-arm64e")
        XCTAssertEqual(arm64e?.version, SemanticVersion("1.0.10"))
        XCTAssertEqual(arm64e?.fileSize, 234567)
        XCTAssertEqual(
            arm64e?.downloadURL.absoluteString,
            "https://1103945342.github.io/Luros/repo/debs/com.fluoxetine.luros_1.0.10_iphoneos-arm64e.deb"
        )

        let arm64 = AppUpdateFeed.parsePagesPackages(packagesText, architecture: "iphoneos-arm64")
        XCTAssertEqual(arm64?.version, SemanticVersion("1.0.10"))
        XCTAssertEqual(
            arm64?.downloadURL.absoluteString,
            "https://1103945342.github.io/Luros/repo/debs/com.fluoxetine.luros_1.0.10_iphoneos-arm64.deb"
        )
    }

    func testGitHubReleaseParsingAndChecksumMatching() {
        let json = """
        {
          "tag_name": "v1.0.10",
          "draft": false,
          "prerelease": false,
          "body": "Fixes & improvements",
          "html_url": "https://github.com/1103945342/Luros/releases/tag/v1.0.10",
          "assets": [
            {
              "name": "com.fluoxetine.luros_1.0.10_iphoneos-arm64e.deb",
              "size": 98765,
              "browser_download_url": "https://github.com/1103945342/Luros/releases/download/v1.0.10/com.fluoxetine.luros_1.0.10_iphoneos-arm64e.deb"
            },
            {
              "name": "SHA256SUMS",
              "size": 256,
              "browser_download_url": "https://github.com/1103945342/Luros/releases/download/v1.0.10/SHA256SUMS"
            }
          ]
        }
        """
        let sums = """
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  com.fluoxetine.luros_1.0.10_iphoneos-arm64.deb
        bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb  com.fluoxetine.luros_1.0.10_iphoneos-arm64e.deb
        """

        let firstPass = AppUpdateFeed.parseGitHubRelease(
            releaseJSON: Data(json.utf8),
            sha256SumsText: nil,
            architecture: "iphoneos-arm64e"
        )
        XCTAssertNil(firstPass.release)
        XCTAssertEqual(
            firstPass.sha256SumsURL?.absoluteString,
            "https://github.com/1103945342/Luros/releases/download/v1.0.10/SHA256SUMS"
        )

        let secondPass = AppUpdateFeed.parseGitHubRelease(
            releaseJSON: Data(json.utf8),
            sha256SumsText: sums,
            architecture: "iphoneos-arm64e"
        )
        XCTAssertEqual(secondPass.release?.version, SemanticVersion("1.0.10"))
        XCTAssertEqual(
            secondPass.release?.sha256,
            "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        )
        XCTAssertEqual(secondPass.release?.releaseNotes, "Fixes & improvements")

        let prereleaseJSON = json.replacingOccurrences(of: "\"prerelease\": false", with: "\"prerelease\": true")
        let ignored = AppUpdateFeed.parseGitHubRelease(
            releaseJSON: Data(prereleaseJSON.utf8),
            sha256SumsText: sums,
            architecture: "iphoneos-arm64e"
        )
        XCTAssertNil(ignored.release)
        XCTAssertNil(ignored.sha256SumsURL)
    }

    func testDepictionChangelogExtraction() {
        let depiction = """
        {
          "class": "DepictionTabView",
          "tabs": [
            {
              "class": "DepictionStackView",
              "tabname": "Changes",
              "views": [
                { "class": "DepictionSubheaderView", "title": "1.0.10" },
                { "class": "DepictionMarkdownView", "markdown": "- Self-update in About" },
                { "class": "DepictionSubheaderView", "title": "1.0.9" },
                { "class": "DepictionMarkdownView", "markdown": "- Previous release" }
              ]
            }
          ]
        }
        """
        XCTAssertEqual(
            AppUpdateFeed.parseDepictionChangelog(data: Data(depiction.utf8), version: "1.0.10"),
            "- Self-update in About"
        )
        XCTAssertEqual(
            AppUpdateFeed.parseDepictionChangelog(data: Data(depiction.utf8), version: "1.0.9"),
            "- Previous release"
        )
        XCTAssertNil(AppUpdateFeed.parseDepictionChangelog(data: Data(depiction.utf8), version: "1.0.8"))
    }
}

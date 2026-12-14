@testable import LurosDebArchive
import Foundation
import Testing

@Suite struct DebRepositoryImportTests {
    private func package(_ version: String, _ architecture: String = "iphoneos-arm64") throws -> DebRepositoryImport.Package {
        try .init(id: "com.example.sample", version: version, architecture: architecture, section: "Tweaks")
    }

    @Test func DebianEquivalentVersionsAndRepositoryNaming() throws {
        let original = try package("1:1.00-0")
        let equivalent = try package("1:1.0")
        let otherArch = try package("1:1.0", "iphoneos-arm64e")
        let history = try package("1:0.9")
        #expect(original.matches(equivalent, acrossArchitectures: false))
        #expect(!original.matches(otherArch, acrossArchitectures: false))
        #expect(original.matches(otherArch, acrossArchitectures: true))
        #expect(!original.matches(history, acrossArchitectures: true))
        #expect(try original.filename(forOverrides: true) == "com.example.sample_1_1.00-0_iphoneos-arm64.deb")
        #expect(try original.filename(forOverrides: false) == "com.example.sample_1%3a1.00-0_iphoneos-arm64.deb")
        #expect(throws: DebRepositoryImport.Failure.self) { try package("1/../../2") }
    }

    @Test func BatchDuplicatesAndConflictsLeaveDistinctVersions() throws {
        let folder = URL(fileURLWithPath: "/unused", isDirectory: true)
        let catalog = DebRepositoryImport.Catalog(
            directory: folder,
            directoryID: .init(device: 0, inode: 0),
            packages: [],
            overrideFile: folder.appendingPathComponent("section-overrides.tsv"),
            overrideBytes: nil,
            overrides: nil,
        )
        let one = try package("1.0")
        let two = try package("2.0")
        func candidate(_ package: DebRepositoryImport.Package, digest: String) -> DebRepositoryImport.Candidate {
            .init(name: "sample.deb", file: folder, package: package, digest: digest)
        }
        let first = candidate(one, digest: "a")
        let second = candidate(two, digest: "b")
        #expect(try catalog.review([first, first, second]).map(\.status) == [.add, .duplicate, .add])
        #expect(try catalog.review([first, candidate(one, digest: "different"), second]).map(\.status) == [.conflict, .conflict, .add])
    }

    @Test func OverrideTableRetainsPackageSections() throws {
        let original = Data("# existing\ncom.example.sample\t系统级插件\n".utf8)
        #expect(try DebRepositoryImport.parseOverrides(original) == ["com.example.sample": "系统级插件"])
        #expect(try DebRepositoryImport.parseOverrides(Data()).isEmpty)
        #expect(throws: DebRepositoryImport.Failure.self) {
            try DebRepositoryImport.parseOverrides(Data("com.example.sample\t主题美化\ncom.example.sample\t去广告\n".utf8))
        }
    }
}

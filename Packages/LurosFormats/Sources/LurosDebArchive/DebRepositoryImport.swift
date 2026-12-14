import LurosDebian
import CryptoKit
import Darwin
import Foundation

/// Local-only intake for user-selected archives, not the build artifact publisher.
/// Only the control archive is read; package contents and maintainer scripts are never run.
public enum DebRepositoryImport {
    public static let maximumFiles = 16
    private static let maximumSize = 100_000_000
    private static let maximumBatchSize = 500_000_000

    public enum Input: Sendable {
        case file(name: String, url: URL)
        case inline(name: String, data: Data)

        fileprivate var name: String {
            switch self {
            case let .file(name, _), let .inline(name, _): name
            }
        }
    }

    public enum Status: Equatable, Sendable {
        case add, duplicate, conflict
    }

    public struct Package: Equatable, Sendable {
        public let id: String
        public let version: String
        public let architecture: String
        public let section: String?

        init(id: String, version: String, architecture: String, section: String?) throws {
            guard id.range(of: #"^[A-Za-z0-9][A-Za-z0-9+.-]+\z"#, options: .regularExpression) != nil,
                  version.range(of: #"^([0-9]+:)?[0-9][A-Za-z0-9.+~:-]*\z"#, options: .regularExpression) != nil,
                  let parsed = DebianVersion.parse(version),
                  parsed.revision.range(of: #"^[A-Za-z0-9.+~]*\z"#, options: .regularExpression) != nil,
                  ["iphoneos-arm", "iphoneos-arm64", "iphoneos-arm64e", "all"].contains(architecture)
            else { throw Failure.invalidControl }
            self.id = id
            self.version = version
            self.architecture = architecture
            self.section = section.flatMap { value in
                value.isEmpty || value.utf8.count > 120 || value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                    ? nil : value
            }
        }

        init(url: URL) throws {
            let control = try DebianControlFile(parsing: DebArchiveReader.repositoryControl(of: .path(url.path)))
            try self.init(id: control.package ?? "", version: control.version ?? "", architecture: control.architecture ?? "", section: control["Section"])
        }

        func matches(_ other: Self, acrossArchitectures: Bool) -> Bool {
            id.lowercased() == other.id.lowercased()
                && (acrossArchitectures || architecture == other.architecture)
                && DebianVersion.compare(version, other.version) == 0
        }

        func filename(forOverrides: Bool) throws -> String {
            let encoded = version.replacingOccurrences(of: ":", with: forOverrides ? "_" : "%3a")
            let name = "\(id)_\(encoded)_\(architecture).deb"
            guard name.utf8.count <= 255 else { throw Failure.invalidControl }
            return name
        }
    }

    public struct Row: Equatable, Sendable {
        public let name: String
        public let package: Package
        public let sha256: String
        public let status: Status
        public let destinationName: String
    }

    public enum Failure: Error {
        case invalidBatch, invalidControl, unreadable(String), tooLarge(String), invalidRepository
        case changed, conflicts, missingSection(String), writeFailed
    }

    public final class Preview: Sendable {
        public let rows: [Row]
        public let overrides: [String: String]?
        public var repositoryName: String { root.lastPathComponent }
        private let root: URL
        private let snapshots: URL
        private let originalOverrides: Data?
        private let directoryID: DirectoryID

        fileprivate init(rows: [Row], catalog: Catalog, root: URL, snapshots: URL) {
            self.rows = rows
            overrides = catalog.overrides
            originalOverrides = catalog.overrideBytes
            directoryID = catalog.directoryID
            self.root = root
            self.snapshots = snapshots
        }

        deinit { try? FileManager.default.removeItem(at: snapshots) }

        /// Apply only the exact batch that was previewed. The caller, not the library,
        /// owns the confirmation. No git, credentials, index generation or network.
        public func apply(sections: [String: String]) throws -> Int {
            try withScope(root) {
                try withCatalog(at: root, exclusive: true) { catalog in
                    guard directoryID == catalog.directoryID,
                          originalOverrides == catalog.overrideBytes else { throw Failure.changed }
                    let candidates = try rows.enumerated().map { index, row in
                        let file = snapshots.appendingPathComponent(String(index))
                        guard try fingerprint(file) == row.sha256 else { throw Failure.changed }
                        return Candidate(name: row.name, file: file, package: row.package, digest: row.sha256)
                    }
                    guard try catalog.review(candidates) == rows else { throw Failure.changed }
                    guard !rows.contains(where: { $0.status == .conflict }) else { throw Failure.conflicts }
                    let additions = zip(candidates, rows).filter { $0.1.status == .add }
                    var overridesToAppend: [String: String] = [:]
                    for (_, row) in additions {
                        let id = row.package.id
                        if let overrides {
                            if overrides[id] == nil {
                                guard let section = sections[id], validSection(section) else { throw Failure.missingSection(id) }
                                overridesToAppend[id] = section
                            }
                        } else if row.package.section == nil {
                            throw Failure.missingSection(id)
                        }
                    }
                    var pending: [(temporary: URL, final: URL)] = []
                    var installed: [URL] = []
                    defer {
                        for (temporary, _) in pending { try? FileManager.default.removeItem(at: temporary) }
                    }
                    do {
                        for (candidate, row) in additions {
                            let temporary = catalog.directory.appendingPathComponent(".import-" + UUID().uuidString)
                            let final = catalog.directory.appendingPathComponent(row.destinationName)
                            pending.append((temporary, final))
                            guard try fingerprint(candidate.file, copyTo: temporary) == row.sha256 else { throw Failure.changed }
                        }
                        for (temporary, final) in pending {
                            // One complete file at a time; never replace an existing name.
                            guard renamex_np(temporary.path, final.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.writeFailed }
                            installed.append(final)
                        }
                        if var bytes = originalOverrides, !overridesToAppend.isEmpty {
                            if !bytes.isEmpty, bytes.last != 10 { bytes.append(10) }
                            for (id, section) in overridesToAppend.sorted(by: { $0.key < $1.key }) {
                                bytes.append(contentsOf: "\(id)\t\(section)\n".utf8)
                            }
                            try bytes.write(to: catalog.overrideFile, options: .atomic)
                        }
                        return installed.count
                    } catch {
                        // The catalog lock also serializes this rollback with repo tooling.
                        for file in installed { try? FileManager.default.removeItem(at: file) }
                        throw error
                    }
                }
            }
        }
    }

    public static func prepare(_ inputs: [Input], destination: URL) throws -> Preview {
        guard (1 ... maximumFiles).contains(inputs.count), inputs.allSatisfy({ $0.name.lowercased().hasSuffix(".deb") }) else {
            throw Failure.invalidBatch
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("deb-import-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            var remaining = maximumBatchSize
            var candidates: [Candidate] = []
            for (index, input) in inputs.enumerated() {
                let file = staging.appendingPathComponent(String(index))
                let limit = min(remaining, maximumSize)
                let digest: String
                switch input {
                case let .file(_, url):
                    digest = try withScope(url) { try fingerprint(url, copyTo: file, limit: limit) }
                case let .inline(_, data):
                    guard data.count <= limit else { throw Failure.tooLarge(input.name) }
                    try data.write(to: file, options: .withoutOverwriting)
                    digest = hex(SHA256.hash(data: data))
                }
                let package: Package
                do { package = try Package(url: file) }
                catch { throw Failure.unreadable(input.name) }
                remaining -= (try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? limit)
                candidates.append(Candidate(name: input.name, file: file, package: package, digest: digest))
            }
            return try withScope(destination) {
                try withCatalog(at: destination, exclusive: false) { catalog in
                    try Preview(rows: catalog.review(candidates), catalog: catalog, root: destination, snapshots: staging)
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }

    struct Candidate {
        let name: String
        let file: URL
        let package: Package
        let digest: String
    }

    struct DirectoryID: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
    }

    struct Catalog {
        let directory: URL
        let directoryID: DirectoryID
        let packages: [(url: URL, package: Package)]
        let overrideFile: URL
        let overrideBytes: Data?
        let overrides: [String: String]?

        func review(_ candidates: [Candidate]) throws -> [Row] {
            try candidates.enumerated().map { index, candidate in
                let package = candidate.package
                let legacy = overrides != nil
                let name = try package.filename(forOverrides: legacy)
                let matching = packages.filter {
                    package.matches($0.package, acrossArchitectures: legacy)
                        || name.caseInsensitiveCompare($0.url.lastPathComponent) == .orderedSame
                }
                let sameBatch = candidates.enumerated().filter { other, value in
                    other != index && package.matches(value.package, acrossArchitectures: legacy)
                }
                let status: Status
                if sameBatch.contains(where: { $0.element.digest != candidate.digest }) || matching.count > 1 {
                    status = .conflict
                } else if let match = matching.first {
                    status = try fingerprint(match.url) == candidate.digest ? .duplicate : .conflict
                } else if sameBatch.contains(where: { $0.offset < index }) {
                    status = .duplicate
                } else {
                    status = .add
                }
                return Row(name: candidate.name, package: package, sha256: candidate.digest, status: status, destinationName: name)
            }
        }
    }

    private static func withScope<T>(_ url: URL, _ work: () throws -> T) rethrows -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return try work()
    }

    private static func withCatalog<T>(at supplied: URL, exclusive: Bool, _ work: (Catalog) throws -> T) throws -> T {
        guard supplied.isFileURL, !supplied.path.utf8.contains(0), let resolved = realpath(supplied.path, nil) else {
            throw Failure.invalidRepository
        }
        defer { free(resolved) }
        let root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
        let directory = root.appendingPathComponent("debs", isDirectory: true)
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidRepository }
        defer { close(fd) }
        guard flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else { throw Failure.changed }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Failure.invalidRepository }
        let directoryID = DirectoryID(device: info.st_dev, inode: info.st_ino)
        let overrideFile = root.appendingPathComponent("section-overrides.tsv")
        let bytes: Data?
        if lstat(overrideFile.path, &info) == 0 {
            bytes = try readOverrideFile(overrideFile)
        } else if errno == ENOENT {
            bytes = nil
        } else {
            throw Failure.invalidRepository
        }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "deb" }
        guard files.count <= 10_000 else { throw Failure.invalidRepository }
        let packages = try files.map { url in
            var fileInfo = stat()
            guard lstat(url.path, &fileInfo) == 0, fileInfo.st_mode & S_IFMT == S_IFREG,
                  fileInfo.st_size <= maximumSize else { throw Failure.unreadable(url.lastPathComponent) }
            do { return (url, try Package(url: url)) }
            catch { throw Failure.unreadable(url.lastPathComponent) }
        }
        return try work(Catalog(directory: directory, directoryID: directoryID, packages: packages, overrideFile: overrideFile, overrideBytes: bytes, overrides: try bytes.map(parseOverrides)))
    }

    private static func readOverrideFile(_ url: URL) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.invalidRepository }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= 1_000_000 else { throw Failure.invalidRepository }
        let bytes = try handle.read(upToCount: 1_000_001) ?? Data()
        guard bytes.count <= 1_000_000 else { throw Failure.invalidRepository }
        return bytes
    }

    static func parseOverrides(_ bytes: Data) throws -> [String: String] {
        guard let text = String(data: bytes, encoding: .utf8) else { throw Failure.invalidRepository }
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 2, !fields[0].isEmpty, validSection(String(fields[1])),
                  result.updateValue(String(fields[1]), forKey: String(fields[0])) == nil
            else { throw Failure.invalidRepository }
        }
        return result
    }

    private static func validSection(_ section: String) -> Bool {
        !section.trimmingCharacters(in: .whitespaces).isEmpty && section.utf8.count <= 120
            && !section.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func fingerprint(_ source: URL, copyTo target: URL? = nil, limit: Int = maximumSize) throws -> String {
        guard source.isFileURL, !source.path.utf8.contains(0) else { throw Failure.unreadable(source.lastPathComponent) }
        let input = open(source.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard input >= 0 else { throw Failure.unreadable(source.lastPathComponent) }
        let reader = FileHandle(fileDescriptor: input, closeOnDealloc: true)
        defer { try? reader.close() }
        var info = stat()
        guard fstat(input, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw Failure.unreadable(source.lastPathComponent) }
        guard info.st_size <= limit else { throw Failure.tooLarge(source.lastPathComponent) }
        var writer: FileHandle?
        if let target {
            let output = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard output >= 0 else { throw Failure.writeFailed }
            writer = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        }
        defer { try? writer?.close() }
        var hasher = SHA256()
        var size = 0
        while let bytes = try reader.read(upToCount: 1 << 20), !bytes.isEmpty {
            size += bytes.count
            guard size <= limit else { throw Failure.tooLarge(source.lastPathComponent) }
            hasher.update(data: bytes)
            try writer?.write(contentsOf: bytes)
        }
        try writer?.synchronize()
        return hex(hasher.finalize())
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

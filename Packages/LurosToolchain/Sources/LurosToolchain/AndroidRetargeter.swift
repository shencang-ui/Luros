import CToolchainSystem
import Foundation

/// Retargets macOS arm64 Mach-O tools shipped in Android Build-Tools,
/// Platform-Tools, CMake/Ninja, and NDK r27d (as well as re-signing iOS
/// OpenJDK 17 binaries) using Luros's in-process `MachOImage` and
/// `LurosCodeSign` signer.
public enum AndroidMachORetargeter {
    public struct Summary: Sendable, Equatable {
        public var patchedFiles: [String]
        public var skippedNonARM64: [String]

        public init(patchedFiles: [String] = [], skippedNonARM64: [String] = []) {
            self.patchedFiles = patchedFiles
            self.skippedNonARM64 = skippedNonARM64
        }
    }

    /// Retargets and signs one Mach-O binary in place when it contains an
    /// arm64 slice. Returns `false` if the file is not a Mach-O or has no
    /// arm64 slice (e.g., Android ELF `.so`, static archive, or x86_64-only `yasm`).
    @discardableResult
    public static func retargetFile(
        at url: URL,
        minimumOS: UInt32 = 0x0010_0000, // iOS 16.0
        identifier: String? = nil,
        dynamicCodesigning: Bool = true
    ) throws -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        let magicBytes = (try? handle.read(upToCount: 4)) ?? Data()
        try? handle.close()
        guard magicBytes.count == 4 else { return false }
        let magic = magicBytes.withUnsafeBytes { $0.load(as: UInt32.self) }
        guard magic == 0xFEED_FACF || magic == 0xBEBA_FECA else {
            return false
        }

        let input = try Data(contentsOf: url)
        var image: MachOImage
        do {
            image = try MachOImage(input)
        } catch {
            // x86_64-only tool (such as NDK bin/yasm) or non-executable Mach-O object.
            return false
        }

        try image.retarget(minimumOS: minimumOS) { flattened, _ in
            flattened
        }
        let signID = identifier ?? "com.fluoxetine.luros.android.\(url.lastPathComponent)"
        let signed = try image.signed(
            identifier: signID,
            forSelfTest: true,
            dynamicCodesigning: dynamicCodesigning
        )

        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = (attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0o755
        try signed.write(to: url, options: .atomic)
        chmod(url.path, mode_t(permissions | 0o755))
        return true
    }

    /// Recursively retargets every arm64 Mach-O executable and dynamic library
    /// under `directory`, skipping symlinks and non-Mach-O payloads (such as
    /// Android target ELF files under `sysroot/`).
    public static func retargetTree(
        under directory: URL,
        dynamicCodesigning: Bool = true
    ) throws -> Summary {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return Summary()
        }

        var summary = Summary()
        let basePath = directory.path
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
            if values?.isSymbolicLink == true || values?.isRegularFile != true {
                continue
            }
            // Never scan Android ELF target sysroots.
            let rel = fileURL.path.hasPrefix(basePath + "/")
                ? String(fileURL.path.dropFirst(basePath.count + 1))
                : fileURL.lastPathComponent
            if rel.contains("/sysroot/") || rel.hasPrefix("sysroot/") {
                continue
            }

            if try retargetFile(at: fileURL, dynamicCodesigning: dynamicCodesigning) {
                summary.patchedFiles.append(rel)
            } else {
                // Record x86_64-only Mach-O tools for diagnostics.
                if let fh = try? FileHandle(forReadingFrom: fileURL),
                   let head = try? fh.read(upToCount: 4),
                   head.count == 4
                {
                    let m = head.withUnsafeBytes { $0.load(as: UInt32.self) }
                    if m == 0xFEED_FACF || m == 0xBEBA_FECA {
                        summary.skippedNonARM64.append(rel)
                    }
                    try? fh.close()
                }
            }
        }
        return summary
    }
}

/// Pure-Swift remote ZIP Central Directory parser and coalesced HTTP Range
/// extractor for selective Android NDK installation.
public enum AndroidRemoteZip {
    public struct Entry: Sendable {
        public let name: String
        public let relativePath: String
        public let compressionMethod: UInt16
        public let crc32: UInt32
        public let compressedSize: UInt32
        public let uncompressedSize: UInt32
        public let externalAttributes: UInt32
        public let localHeaderOffset: UInt64
    }

    public struct Batch: Sendable {
        public let start: UInt64
        public let end: UInt64
        public let entries: [Entry]
    }

    /// Parses the ZIP End-of-Central-Directory record from the tail slice.
    public static func parseEOCD(tail: Data) throws -> (cdOffset: UInt64, cdSize: UInt64) {
        let sig = Data([0x50, 0x4B, 0x05, 0x06])
        guard let range = tail.range(of: sig, options: .backwards) else {
            throw ToolchainFailure("ZIP End-of-Central-Directory signature not found")
        }
        let base = range.lowerBound
        guard base + 22 <= tail.endIndex else {
            throw ToolchainFailure("Truncated ZIP EOCD record")
        }
        let cdSize = UInt64(readU32(tail, at: base + 12))
        let cdOffset = UInt64(readU32(tail, at: base + 16))
        return (cdOffset, cdSize)
    }

    /// Parses matching entries from a ZIP Central Directory buffer.
    public static func parseCentralDirectory(
        _ cd: Data,
        filter: (String) -> Bool
    ) throws -> [Entry] {
        var pos = 0
        var entries: [Entry] = []
        while pos + 46 <= cd.count {
            let sig = readU32(cd, at: pos)
            guard sig == 0x0201_4B50 else {
                throw ToolchainFailure("Invalid ZIP Central Directory signature at offset \(pos)")
            }
            let method = readU16(cd, at: pos + 10)
            let crc = readU32(cd, at: pos + 16)
            let csz = readU32(cd, at: pos + 20)
            let usz = readU32(cd, at: pos + 24)
            let nameLen = Int(readU16(cd, at: pos + 28))
            let extraLen = Int(readU16(cd, at: pos + 30))
            let commentLen = Int(readU16(cd, at: pos + 32))
            let extAttr = readU32(cd, at: pos + 38)
            let localOffset = UInt64(readU32(cd, at: pos + 42))

            let nameStart = pos + 46
            let nextPos = nameStart + nameLen + extraLen + commentLen
            guard nextPos <= cd.count else {
                throw ToolchainFailure("Truncated ZIP Central Directory entry")
            }
            let nameData = cd.subdata(in: nameStart ..< nameStart + nameLen)
            let name = String(decoding: nameData, as: UTF8.self)
            pos = nextPos

            guard filter(name) else { continue }
            let rel: String
            if let slash = name.firstIndex(of: "/") {
                rel = String(name[name.index(after: slash)...])
            } else {
                rel = name
            }
            guard !rel.isEmpty, !rel.split(separator: "/").contains("..") else { continue }
            entries.append(Entry(
                name: name,
                relativePath: rel,
                compressionMethod: method,
                crc32: crc,
                compressedSize: csz,
                uncompressedSize: usz,
                externalAttributes: extAttr,
                localHeaderOffset: localOffset
            ))
        }
        return entries.sorted { $0.localHeaderOffset < $1.localHeaderOffset }
    }

    /// Merges adjacent ZIP entries into bounded HTTP Range batches.
    public static func coalesceBatches(
        entries: [Entry],
        archiveTotalSize: UInt64,
        maxGap: UInt64 = 256 * 1024,
        maxBatchBytes: UInt64 = 12 * 1024 * 1024
    ) -> [Batch] {
        var batches: [Batch] = []
        var curEntries: [Entry] = []
        var curStart: UInt64 = 0
        var curEnd: UInt64 = 0

        for entry in entries {
            let estStart = entry.localHeaderOffset
            let estEnd = entry.localHeaderOffset + 30 + UInt64(entry.name.utf8.count) + 512 + UInt64(entry.compressedSize)
            if curEntries.isEmpty {
                curEntries = [entry]
                curStart = estStart
                curEnd = estEnd
            } else if estStart >= curEnd,
                      estStart - curEnd <= maxGap,
                      max(curEnd, estEnd) - curStart <= maxBatchBytes
            {
                curEntries.append(entry)
                curEnd = max(curEnd, estEnd)
            } else {
                batches.append(Batch(start: curStart, end: min(curEnd, archiveTotalSize - 1), entries: curEntries))
                curEntries = [entry]
                curStart = estStart
                curEnd = estEnd
            }
        }
        if !curEntries.isEmpty {
            batches.append(Batch(start: curStart, end: min(curEnd, archiveTotalSize - 1), entries: curEntries))
        }
        return batches
    }

    /// Extracts all entries in `batch` from the downloaded byte slice,
    /// verifying CRC32 and recreating UNIX symlinks and file modes.
    public static func extractBatch(_ batch: Batch, data: Data, into destination: URL) throws {
        let fm = FileManager.default
        for entry in batch.entries {
            let offset = Int(entry.localHeaderOffset - batch.start)
            guard offset >= 0, offset + 30 <= data.count else {
                throw ToolchainFailure("ZIP local header outside batch for \(entry.name)")
            }
            guard readU32(data, at: offset) == 0x0403_4B50 else {
                throw ToolchainFailure("Bad ZIP local header signature for \(entry.name)")
            }
            let nameLen = Int(readU16(data, at: offset + 26))
            let extraLen = Int(readU16(data, at: offset + 28))
            let dataStart = offset + 30 + nameLen + extraLen
            let dataEnd = dataStart + Int(entry.compressedSize)
            guard dataEnd <= data.count else {
                throw ToolchainFailure("ZIP payload exceeds batch for \(entry.name)")
            }
            let compressed = data.subdata(in: dataStart ..< dataEnd)
            let payload: Data
            switch entry.compressionMethod {
            case 0:
                payload = compressed
            case 8:
                payload = try inflateRawDeflate(compressed, expectedSize: Int(entry.uncompressedSize))
            default:
                throw ToolchainFailure("Unsupported ZIP compression method \(entry.compressionMethod) for \(entry.name)")
            }

            let actualCRC = payload.withUnsafeBytes { ptr -> UInt32 in
                guard let base = ptr.bindMemory(to: Bytef.self).baseAddress else { return 0 }
                return UInt32(CToolchainSystem.crc32(0, base, uInt(payload.count)))
            }
            guard actualCRC == entry.crc32 else {
                throw ToolchainFailure("CRC32 mismatch extracting \(entry.name)")
            }

            let outURL = destination.appendingPathComponent(entry.relativePath)
            try fm.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: outURL.path) || (try? fm.attributesOfItem(atPath: outURL.path)) != nil {
                try? fm.removeItem(at: outURL)
            }

            let unixMode = (entry.externalAttributes >> 16) & 0xFFFF
            if (unixMode & 0o170000) == 0o120000 {
                let target = String(decoding: payload, as: UTF8.self)
                try fm.createSymbolicLink(atPath: outURL.path, withDestinationPath: target)
            } else {
                try payload.write(to: outURL, options: .atomic)
                if unixMode != 0 {
                    chmod(outURL.path, mode_t(unixMode & 0o777))
                }
            }
        }
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if expectedSize == 0, compressed.isEmpty {
            return Data()
        }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ToolchainFailure("zlib inflateInit2 failed (\(initStatus))")
        }
        defer { inflateEnd(&stream) }

        var output = Data(count: max(expectedSize, 1024))
        var produced = 0

        try compressed.withUnsafeBytes { inBuf in
            guard let inBase = inBuf.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(compressed.count)

            while true {
                if produced == output.count {
                    output.count = max(output.count * 2, produced + 4096)
                }
                let outCount = output.count
                let status: Int32 = output.withUnsafeMutableBytes { outBuf in
                    guard let outBase = outBuf.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = outBase.advanced(by: produced)
                    stream.avail_out = uInt(outCount - produced)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                produced = Int(stream.total_out)
                if status == Z_STREAM_END {
                    break
                }
                if status != Z_OK {
                    throw ToolchainFailure("zlib inflate failed (\(status))")
                }
            }
        }
        output.count = produced
        return output
    }

    private static func readU16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[data.startIndex + offset])
            | (UInt16(data[data.startIndex + offset + 1]) << 8)
    }

    private static func readU32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset])
            | (UInt32(data[data.startIndex + offset + 1]) << 8)
            | (UInt32(data[data.startIndex + offset + 2]) << 16)
            | (UInt32(data[data.startIndex + offset + 3]) << 24)
    }
}

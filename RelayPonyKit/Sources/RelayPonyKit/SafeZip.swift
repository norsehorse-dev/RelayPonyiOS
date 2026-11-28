//
//  SafeZip.swift
//  RelayPonyKit
//
//  The folder extractor (PROTOCOL_v3 section 12), the twin of the Android SafeZip. Every archive
//  is treated as hostile: `plan` reads the central directory and checks every entry before
//  anything is written, and `extract` writes each file through a caller-supplied sink, stopping
//  at the declared size and checking the CRC. Nothing here touches the filesystem; the caller
//  decides where the planned paths land, so links, absolute paths and parent references never
//  reach it. Both platforms run vectors/zip_corpus.json.
//
//  String handling works on Unicode scalars, not Characters, so a combining mark after a "/" or
//  "." cannot hide it the way grapheme clustering would. That keeps the results identical to the
//  Kotlin version, which works on UTF-16 units.
//

import Foundation
import Compression

/// Random access to an archive's bytes.
public protocol ZipSource: AnyObject {
    var size: Int64 { get }
    /// Up to `count` bytes at `offset`; fewer (or none) at the end.
    func read(at offset: Int64, count: Int) throws -> [UInt8]
}

public final class FileZipSource: ZipSource {
    private let handle: FileHandle
    public let size: Int64

    public init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
        size = Int64(try handle.seekToEnd())
    }

    deinit { try? handle.close() }

    public func read(at offset: Int64, count: Int) throws -> [UInt8] {
        try handle.seek(toOffset: UInt64(offset))
        return [UInt8](try handle.read(upToCount: count) ?? Data())
    }
}

public final class DataZipSource: ZipSource {
    private let bytes: [UInt8]
    public var size: Int64 { Int64(bytes.count) }

    public init(_ data: Data) { bytes = [UInt8](data) }

    public func read(at offset: Int64, count: Int) throws -> [UInt8] {
        guard offset >= 0, offset < Int64(bytes.count) else { return [] }
        let start = Int(offset)
        return Array(bytes[start..<min(bytes.count, start + count)])
    }
}

/// Where one extracted file's bytes go.
public protocol ZipSink: AnyObject {
    func write(_ bytes: UnsafeRawBufferPointer) throws
    func close() throws
}

public final class FileZipSink: ZipSink {
    private let handle: FileHandle

    /// Creates (or truncates) the file at `url`.
    public init(url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: url)
    }

    public func write(_ bytes: UnsafeRawBufferPointer) throws {
        try handle.write(contentsOf: Data(bytes))
    }

    public func close() throws { try handle.close() }
}

/// Why an archive was refused (PROTOCOL_v3 section 12.5). Raw values match the corpus.
public enum ZipRefusal: String, Sendable, CaseIterable {
    case notAZip = "NOT_A_ZIP"
    case multiDisk = "MULTI_DISK"
    case corrupt = "CORRUPT"
    case encrypted = "ENCRYPTED"
    case unsupportedMethod = "UNSUPPORTED_METHOD"
    case unsafePath = "UNSAFE_PATH"
    case tooDeep = "TOO_DEEP"
    case tooManyEntries = "TOO_MANY_ENTRIES"
    case tooLarge = "TOO_LARGE"
    case noSpace = "NO_SPACE"
    case conflict = "CONFLICT"
    case overlap = "OVERLAP"
}

public struct UnsafeArchiveError: Error, Equatable, CustomStringConvertible {
    public let reason: ZipRefusal
    public let detail: String
    public var description: String { "\(reason.rawValue): \(detail)" }
}

public enum SafeZip {
    public static let maxDepth = 32
    public static let maxComponentBytes = 200
    static let maxCentralDirectoryBytes: Int64 = 64 << 20

    private static let sigLocal: UInt32 = 0x0403_4b50
    private static let sigCentral: UInt32 = 0x0201_4b50
    private static let sigEnd: UInt32 = 0x0605_4b50
    private static let sigEnd64: UInt32 = 0x0606_4b50
    private static let sigLocator: UInt32 = 0x0706_4b50

    /// One file to write. `path` is relative to the root folder, "/"-separated.
    public struct FileEntry: Sendable, Equatable {
        public let path: String
        public let size: Int64
        let method: Int
        let crc: UInt32
        let compressedSize: Int64
        let dataStart: Int64
    }

    /// What an archive will produce: a root folder name, the files in central-directory order,
    /// the explicit (possibly empty) directories, and how many files were skipped.
    public struct Plan: Sendable {
        public let root: String
        public let files: [FileEntry]
        public let dirs: [String]
        public let skipped: Int
        public var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    }

    private struct Raw {
        var comps: [String]
        let isDir: Bool
        let size: Int64
        let method: Int
        let crc: UInt32
        let compressedSize: Int64
        let dataStart: Int64
    }

    // MARK: - Plan (sections 12.2 and 12.3)

    public static func plan(_ source: ZipSource, archiveName: String,
                            limits: TransferLimits = .default) throws -> Plan {
        let size = source.size
        if size < 22 { throw refuse(.notAZip, "too short") }

        let tailLen = Int(min(size, 22 + 0xFFFF))
        let tail = try readFully(source, at: size - Int64(tailLen), count: tailLen)
        var eocdAt = -1
        var i = tailLen - 22
        while i >= 0 {
            if le32(tail, i) == sigEnd && i + 22 + Int(le16(tail, i + 20)) == tailLen { eocdAt = i; break }
            i -= 1
        }
        if eocdAt < 0 { throw refuse(.notAZip, "no end of central directory") }
        let eocdPos = size - Int64(tailLen) + Int64(eocdAt)
        let disk = le16(tail, eocdAt + 4)
        let cdDisk = le16(tail, eocdAt + 6)
        var onDisk = Int64(le16(tail, eocdAt + 8))
        var total = Int64(le16(tail, eocdAt + 10))
        var cdSize = Int64(le32(tail, eocdAt + 12))
        var cdOffset = Int64(le32(tail, eocdAt + 16))
        var cdLimit = eocdPos
        if disk != 0 || cdDisk != 0 || onDisk != total { throw refuse(.multiDisk, "spanned archive") }

        if total == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            if eocdPos < 20 { throw refuse(.corrupt, "zip64 locator missing") }
            let loc = try readFully(source, at: eocdPos - 20, count: 20)
            if le32(loc, 0) != sigLocator { throw refuse(.corrupt, "zip64 locator missing") }
            if le32(loc, 4) != 0 || le32(loc, 16) > 1 { throw refuse(.multiDisk, "spanned zip64 archive") }
            let end64 = le64(loc, 8)
            if end64 < 0 || end64 + 56 > eocdPos - 20 { throw refuse(.corrupt, "zip64 record out of bounds") }
            let rec = try readFully(source, at: end64, count: 56)
            if le32(rec, 0) != sigEnd64 { throw refuse(.corrupt, "zip64 record missing") }
            if le32(rec, 16) != 0 || le32(rec, 20) != 0 { throw refuse(.multiDisk, "spanned zip64 archive") }
            onDisk = le64(rec, 24)
            total = le64(rec, 32)
            cdSize = le64(rec, 40)
            cdOffset = le64(rec, 48)
            if onDisk != total { throw refuse(.multiDisk, "spanned zip64 archive") }
            cdLimit = end64
        }
        if total < 0 || total > Int64(limits.maxEntries) {
            throw refuse(.tooManyEntries, "\(total) entries (limit \(limits.maxEntries))")
        }
        if cdOffset < 0 || cdSize < 0 || cdSize > maxCentralDirectoryBytes || cdOffset + cdSize > cdLimit {
            throw refuse(.corrupt, "central directory out of bounds")
        }
        let cd = try readFully(source, at: cdOffset, count: Int(cdSize))

        var raws: [Raw] = []
        var spans: [(Int64, Int64)] = []
        var skipped = 0
        var declared: Int64 = 0
        var p = 0
        for _ in 0..<total {
            if p + 46 > cd.count || le32(cd, p) != sigCentral { throw refuse(.corrupt, "bad central header") }
            let madeBy = Int(le16(cd, p + 4))
            let flags = Int(le16(cd, p + 8))
            let method = Int(le16(cd, p + 10))
            let crc = le32(cd, p + 16)
            var csize = Int64(le32(cd, p + 20))
            var usize = Int64(le32(cd, p + 24))
            let nameLen = Int(le16(cd, p + 28))
            let extraLen = Int(le16(cd, p + 30))
            let commentLen = Int(le16(cd, p + 32))
            var diskStart = Int64(le16(cd, p + 34))
            let extAttr = le32(cd, p + 38)
            var localOffset = Int64(le32(cd, p + 42))
            let nameAt = p + 46
            let extraAt = nameAt + nameLen
            let next = extraAt + extraLen + commentLen
            if next > cd.count { throw refuse(.corrupt, "central header overruns") }

            if usize == 0xFFFF_FFFF || csize == 0xFFFF_FFFF || localOffset == 0xFFFF_FFFF || diskStart == 0xFFFF {
                var q = extraAt
                var found = false
                while q + 4 <= extraAt + extraLen {
                    let id = le16(cd, q)
                    let len = Int(le16(cd, q + 2))
                    if q + 4 + len > extraAt + extraLen { break }
                    if id == 1 {
                        var r = q + 4
                        let end = r + len
                        func take8() throws -> Int64 {
                            if r + 8 > end { throw refuse(.corrupt, "short zip64 field") }
                            defer { r += 8 }
                            return le64(cd, r)
                        }
                        if usize == 0xFFFF_FFFF { usize = try take8() }
                        if csize == 0xFFFF_FFFF { csize = try take8() }
                        if localOffset == 0xFFFF_FFFF { localOffset = try take8() }
                        if diskStart == 0xFFFF {
                            if r + 4 > end { throw refuse(.corrupt, "short zip64 field") }
                            diskStart = Int64(le32(cd, r))
                        }
                        found = true
                        break
                    }
                    q += 4 + len
                }
                if !found { throw refuse(.corrupt, "zip64 field missing") }
            }
            if diskStart != 0 { throw refuse(.multiDisk, "entry on another disk") }
            if usize < 0 || csize < 0 || localOffset < 0 { throw refuse(.corrupt, "size out of range") }

            if flags & 1 != 0 { throw refuse(.encrypted, "encrypted entry") }
            if method != 0 && method != 8 { throw refuse(.unsupportedMethod, "method \(method)") }

            let name = decodeName(Array(cd[nameAt..<extraAt])).replacingOccurrences(of: "\\", with: "/")
            let isDir = name.unicodeScalars.last == "/"
            let comps = try splitPath(name)
            let isLink = (madeBy >> 8) == 3 && ((extAttr >> 16) & 0xF000) == 0xA000

            if !isDir && usize > limits.maxFileBytes {
                throw refuse(.tooLarge, "entry is \(usize) bytes (limit \(limits.maxFileBytes))")
            }

            if localOffset + 30 > cdOffset { throw refuse(.corrupt, "local header out of bounds") }
            let local = try readFully(source, at: localOffset, count: 30)
            if le32(local, 0) != sigLocal { throw refuse(.corrupt, "bad local header") }
            let dataStart = localOffset + 30 + Int64(le16(local, 26)) + Int64(le16(local, 28))
            if dataStart + csize > cdOffset { throw refuse(.corrupt, "entry data out of bounds") }
            if method == 0 && csize != usize { throw refuse(.corrupt, "stored sizes differ") }
            spans.append((localOffset, dataStart + csize))

            let junk = comps.contains("__MACOSX") || comps.last == ".DS_Store"
            if comps.isEmpty || (isLink && !isDir) || junk {
                if !isDir { skipped += 1 }
            } else {
                if !isDir {
                    declared += usize
                    if declared > limits.maxTransferBytes {
                        throw refuse(.tooLarge, "archive exceeds \(limits.maxTransferBytes) bytes")
                    }
                }
                raws.append(Raw(comps: comps, isDir: isDir, size: usize, method: method, crc: crc,
                                compressedSize: csize, dataStart: dataStart))
            }
            p = next
        }

        spans.sort { $0.0 < $1.0 }
        if spans.count > 1 {
            for k in 1..<spans.count where spans[k].0 < spans[k - 1].1 {
                throw refuse(.overlap, "entries share bytes")
            }
        }

        // Root: one shared top folder becomes the root; otherwise a folder named after the archive.
        let first = raws.first?.comps.first
        let shared = first != nil
            && raws.contains { !$0.isDir }
            && raws.allSatisfy { $0.comps.first == first && ($0.isDir || $0.comps.count >= 2) }
        let root: String
        var placed = raws
        if shared, let first {
            root = first
            for k in placed.indices { placed[k].comps.removeFirst() }
        } else {
            var base = archiveName
            if base.lowercased().hasSuffix(".zip") { base = String(base.unicodeScalars.dropLast(4)) }
            if let cut = base.unicodeScalars.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
                base = String(base.unicodeScalars[base.unicodeScalars.index(after: cut)...])
            }
            root = component(base, fallback: "Folder")
        }

        var taken: [String: Bool] = [:]  // folded path -> is a file
        var files: [FileEntry] = []
        var dirs: [String] = []
        for r in placed where !r.comps.isEmpty {
            let dirCount = r.isDir ? r.comps.count : r.comps.count - 1
            if dirCount >= 1 {
                for k in 1...dirCount {
                    let key = fold(r.comps[0..<k].joined(separator: "/"))
                    if taken[key] == true { throw refuse(.conflict, "a file and a folder share a name") }
                    taken[key] = false
                }
            }
            if r.isDir {
                let path = r.comps.joined(separator: "/")
                if !dirs.contains(path) { dirs.append(path) }
                continue
            }
            let parent = Array(r.comps.dropLast())
            let original = r.comps[r.comps.count - 1]
            var leaf = original
            var key = fold((parent + [leaf]).joined(separator: "/"))
            if taken[key] == false { throw refuse(.conflict, "a file and a folder share a name") }
            var copy = 2
            while taken[key] != nil {
                leaf = numbered(original, copy)
                copy += 1
                key = fold((parent + [leaf]).joined(separator: "/"))
            }
            taken[key] = true
            files.append(FileEntry(path: (parent + [leaf]).joined(separator: "/"), size: r.size, method: r.method,
                                   crc: r.crc, compressedSize: r.compressedSize, dataStart: r.dataStart))
        }

        if let freeBytes = limits.freeBytes {
            let available = freeBytes()
            if declared + limits.freeSpaceMarginBytes > available {
                throw refuse(.noSpace, "need \(declared) bytes plus margin, \(available) available")
            }
        }
        return Plan(root: root, files: files, dirs: dirs, skipped: skipped)
    }

    // MARK: - Extract (section 12.4)

    /// Writes every file in `plan` through the sink `open` returns for it. Each sink receives at
    /// most the declared size; a short, long or corrupt entry throws `.corrupt`. The caller removes
    /// what it wrote on failure.
    public static func extract(_ source: ZipSource, plan: Plan,
                               open: (FileEntry) throws -> ZipSink) throws {
        for f in plan.files {
            let sink = try open(f)
            var closed = false
            defer { if !closed { try? sink.close() } }
            var crc = CRC32()
            var written: Int64 = 0
            let emit: (UnsafeRawBufferPointer) throws -> Void = { chunk in
                if written + Int64(chunk.count) > f.size {
                    throw SafeZip.refuse(.corrupt, "\(f.path) is longer than declared")
                }
                try sink.write(chunk)
                crc.update(chunk)
                written += Int64(chunk.count)
            }
            if f.method == 0 {
                var pos = f.dataStart
                var left = f.compressedSize
                while left > 0 {
                    let bytes = try source.read(at: pos, count: Int(min(left, 64 * 1024)))
                    if bytes.isEmpty { throw refuse(.corrupt, "\(f.path) is truncated") }
                    try bytes.withUnsafeBytes { try emit($0) }
                    pos += Int64(bytes.count)
                    left -= Int64(bytes.count)
                }
            } else {
                try inflate(source, f, emit: emit)
            }
            closed = true
            try sink.close()
            if written != f.size { throw refuse(.corrupt, "\(f.path) is shorter than declared") }
            if crc.value != f.crc { throw refuse(.corrupt, "\(f.path) fails its CRC") }
        }
    }

    /// Raw DEFLATE through the Compression framework (COMPRESSION_ZLIB is RFC 1951 without a
    /// header). No byte is ever added past the compressed span, so a truncated stream stays
    /// truncated.
    private static func inflate(_ source: ZipSource, _ f: FileEntry,
                                emit: (UnsafeRawBufferPointer) throws -> Void) throws {
        let chunk = 64 * 1024
        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer {
            inBuf.deallocate()
            outBuf.deallocate()
            stream.deallocate()
        }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw refuse(.corrupt, "cannot start inflate")
        }
        defer { compression_stream_destroy(stream) }
        stream.pointee.src_ptr = UnsafePointer(inBuf)
        stream.pointee.src_size = 0

        var pos = f.dataStart
        var left = f.compressedSize
        while true {
            if stream.pointee.src_size == 0 && left > 0 {
                let bytes = try source.read(at: pos, count: Int(min(Int64(chunk), left)))
                if bytes.isEmpty { throw refuse(.corrupt, "\(f.path) is truncated") }
                bytes.withUnsafeBufferPointer { inBuf.update(from: $0.baseAddress!, count: bytes.count) }
                stream.pointee.src_ptr = UnsafePointer(inBuf)
                stream.pointee.src_size = bytes.count
                pos += Int64(bytes.count)
                left -= Int64(bytes.count)
            }
            stream.pointee.dst_ptr = outBuf
            stream.pointee.dst_size = chunk
            let srcBefore = stream.pointee.src_size
            let flags = left == 0 ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
            let status = compression_stream_process(stream, flags)
            let produced = chunk - stream.pointee.dst_size
            if produced > 0 { try emit(UnsafeRawBufferPointer(start: outBuf, count: produced)) }
            if status == COMPRESSION_STATUS_END { return }
            if status != COMPRESSION_STATUS_OK { throw refuse(.corrupt, "\(f.path) is not valid deflate data") }
            if produced == 0 && stream.pointee.src_size == srcBefore {
                throw refuse(.corrupt, "\(f.path) is truncated")
            }
        }
    }

    // MARK: - Paths (section 12.3)

    private static func decodeName(_ bytes: [UInt8]) -> String {
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return utf8 }
        return String(bytes.map { Character(Unicode.Scalar($0)) })
    }

    /// Validated, cleaned components; throws on anything that could leave the root.
    private static func splitPath(_ name: String) throws -> [String] {
        let scalars = name.unicodeScalars
        if scalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw refuse(.unsafePath, "control character in name")
        }
        if scalars.first == "/" { throw refuse(.unsafePath, "absolute path") }
        let head = Array(scalars.prefix(2))
        if head.count == 2, head[1] == ":",
           (0x41...0x5A).contains(head[0].value) || (0x61...0x7A).contains(head[0].value) {
            throw refuse(.unsafePath, "drive letter")
        }
        var out: [String] = []
        for part in scalars.split(separator: "/", omittingEmptySubsequences: false) {
            let raw = String(String.UnicodeScalarView(part))
            if raw.isEmpty || raw == "." { continue }
            let compat = raw.precomposedStringWithCompatibilityMapping
            if compat == ".." { throw refuse(.unsafePath, "parent reference") }
            if compat.unicodeScalars.contains(where: { $0 == "/" || $0 == "\\" }) {
                throw refuse(.unsafePath, "separator in name")
            }
            if compat == "." { continue }
            out.append(component(raw, fallback: "_"))
        }
        if out.count > maxDepth { throw refuse(.tooDeep, "\(out.count) levels (limit \(maxDepth))") }
        return out
    }

    private static let reserved: Set<Unicode.Scalar> = ["\"", "*", ":", "<", ">", "?", "|"]

    /// NFC, reserved characters to "_", no trailing dots or spaces, no leading spaces, capped.
    private static func component(_ raw: String, fallback: String) -> String {
        var scalars = Array(raw.precomposedStringWithCanonicalMapping.unicodeScalars)
        let underscore: Unicode.Scalar = "_"
        scalars = scalars.map { reserved.contains($0) ? underscore : $0 }
        while let last = scalars.last, last == " " || last == "." { scalars.removeLast() }
        while let firstScalar = scalars.first, firstScalar == " " { scalars.removeFirst() }
        if scalars.isEmpty { return fallback }
        return cap(String(String.UnicodeScalarView(scalars)))
    }

    private static func cap(_ name: String) -> String {
        if name.utf8.count <= maxComponentBytes { return name }
        // Extension rule in UTF-16 units, matching Kotlin's String indices.
        let units = Array(name.utf16)
        var ext = ""
        if let dot = units.lastIndex(of: 0x2E), dot > 0, units.count - dot <= 16 {
            ext = String(decoding: units[dot...], as: UTF16.self)
        }
        let budget = maxComponentBytes - ext.utf8.count
        let stemScalars = Array(name.unicodeScalars.dropLast(ext.unicodeScalars.count))
        var kept: [Unicode.Scalar] = []
        var used = 0
        for s in stemScalars {
            let n = String(s).utf8.count
            if used + n > budget { break }
            kept.append(s)
            used += n
        }
        while let last = kept.last, last == " " || last == "." { kept.removeLast() }
        let base = kept.isEmpty ? "_" : String(String.UnicodeScalarView(kept))
        return base + ext
    }

    /// "name.ext" -> "name (n).ext"; a leading-dot name keeps its dot.
    private static func numbered(_ leaf: String, _ n: Int) -> String {
        let scalars = Array(leaf.unicodeScalars)
        if let dot = scalars.lastIndex(of: "."), dot > 0 {
            let stem = String(String.UnicodeScalarView(scalars[..<dot]))
            let ext = String(String.UnicodeScalarView(scalars[dot...]))
            return "\(stem) (\(n))\(ext)"
        }
        return "\(leaf) (\(n))"
    }

    private static func fold(_ path: String) -> String { path.lowercased() }

    // MARK: - Bytes

    private static func refuse(_ reason: ZipRefusal, _ detail: String) -> UnsafeArchiveError {
        UnsafeArchiveError(reason: reason, detail: detail)
    }

    private static func readFully(_ source: ZipSource, at offset: Int64, count: Int) throws -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(count)
        while out.count < count {
            let chunk = try source.read(at: offset + Int64(out.count), count: count - out.count)
            if chunk.isEmpty { throw refuse(.corrupt, "unexpected end of archive") }
            out.append(contentsOf: chunk)
        }
        return out
    }

    private static func le16(_ b: [UInt8], _ at: Int) -> UInt16 {
        UInt16(b[at]) | (UInt16(b[at + 1]) << 8)
    }

    private static func le32(_ b: [UInt8], _ at: Int) -> UInt32 {
        UInt32(le16(b, at)) | (UInt32(le16(b, at + 2)) << 16)
    }

    /// Unsigned 64-bit read as Int64; a value past Int64.max comes back negative and is refused.
    private static func le64(_ b: [UInt8], _ at: Int) -> Int64 {
        Int64(bitPattern: UInt64(le32(b, at)) | (UInt64(le32(b, at + 4)) << 32))
    }
}

/// CRC-32 (IEEE 802.3, reflected), table driven.
struct CRC32 {
    private static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1) }
        return c
    }

    private var state: UInt32 = 0xFFFF_FFFF

    mutating func update(_ bytes: UnsafeRawBufferPointer) {
        var c = state
        CRC32.table.withUnsafeBufferPointer { t in
            for b in bytes { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        state = c
    }

    var value: UInt32 { state ^ 0xFFFF_FFFF }
}

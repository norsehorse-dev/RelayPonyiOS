//
//  TransferLimits.swift
//  RelayPonyKit
//
//  Receive-side ceilings (audit 2.5), the iOS twin of the Android TransferLimits. Enforced on
//  bytes actually received, never on the sizes the sender declares in its manifest, because the
//  manifest is sender-controlled. The declared total is only used as a cheap early reject against
//  free space.
//
//  iOS receive spools each file's ciphertext to a temp file before decrypting it, so the running
//  checks are on ciphertext bytes (with an allowance for age STREAM and framing overhead), and the
//  decrypted size is checked again once a file lands.
//

import Foundation

public enum TransferLimitError: Error, Equatable, LocalizedError {
    case tooLarge(String)
    case insufficientSpace(needed: Int64, available: Int64)
    case badManifest(String)

    public var errorDescription: String? {
        switch self {
        case .tooLarge(let why): return "Transfer too large: \(why)"
        case .insufficientSpace: return "Not enough free space for this transfer"
        case .badManifest(let why): return "Invalid transfer: \(why)"
        }
    }
}

public struct TransferLimits: Sendable {
    public static let maxFileBytes: Int64 = 16 << 30
    public static let maxTransferBytes: Int64 = 64 << 30
    public static let freeSpaceMarginBytes: Int64 = 500 << 20
    /// How often, in received bytes, the free-space margin is re-checked.
    public static let freeSpaceRecheckBytes: Int64 = 8 << 20

    public var maxFileBytes: Int64
    public var maxTransferBytes: Int64
    public var maxEntries: Int
    public var freeSpaceMarginBytes: Int64
    /// Usable bytes where received data lands. Nil skips the free-space checks (tests).
    public var freeBytes: (@Sendable () -> Int64)?

    public init(maxFileBytes: Int64 = TransferLimits.maxFileBytes,
                maxTransferBytes: Int64 = TransferLimits.maxTransferBytes,
                maxEntries: Int = WireProtocol.maxManifestEntries,
                freeSpaceMarginBytes: Int64 = TransferLimits.freeSpaceMarginBytes,
                freeBytes: (@Sendable () -> Int64)? = nil) {
        self.maxFileBytes = maxFileBytes
        self.maxTransferBytes = maxTransferBytes
        self.maxEntries = maxEntries
        self.freeSpaceMarginBytes = freeSpaceMarginBytes
        self.freeBytes = freeBytes
    }

    public static let `default` = TransferLimits()

    /// The default ceilings, with free space measured on the volume that holds `directory`.
    public static func forDevice(directory: URL) -> TransferLimits {
        TransferLimits(freeBytes: { availableCapacity(at: directory) })
    }

    /// Ciphertext allowance for `plainBytes` of plaintext: age STREAM adds 16 bytes per 64 KiB
    /// chunk, framing 5 bytes per frame, plus headers. 1/1024 + 8 MiB covers it. Same as Android.
    public static func maxCipherBytes(forPlain plainBytes: Int64) -> Int64 {
        plainBytes + plainBytes / 1024 + (8 << 20)
    }

    /// Rejects a decrypted manifest before any file body is read.
    public func checkManifest(_ manifest: Manifest) throws {
        let files = manifest.files
        if files.count > maxEntries {
            throw TransferLimitError.tooLarge("\(files.count) files (limit \(maxEntries))")
        }
        var declared: Int64 = 0
        for f in files {
            if f.size < 0 { throw TransferLimitError.badManifest("negative file size") }
            if f.size > maxFileBytes { throw TransferLimitError.tooLarge("file over \(maxFileBytes) bytes") }
            declared += f.size
            if declared > maxTransferBytes { throw TransferLimitError.tooLarge("transfer over \(maxTransferBytes) bytes") }
        }
        if let freeBytes {
            let free = freeBytes()
            if declared + freeSpaceMarginBytes > free {
                throw TransferLimitError.insufficientSpace(needed: declared, available: free)
            }
        }
    }

    /// Throws once the free-space margin would be crossed by writing `n` more bytes.
    func checkSpace(adding n: Int64) throws {
        guard let freeBytes else { return }
        let available = freeBytes()
        if available - n < freeSpaceMarginBytes {
            throw TransferLimitError.insufficientSpace(needed: n, available: available)
        }
    }

    static func availableCapacity(at url: URL) -> Int64 {
        let probe = FileManager.default.fileExists(atPath: url.path) ? url : FileManager.default.temporaryDirectory
        if let values = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
           let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value {
            return free
        }
        return Int64.max
    }
}

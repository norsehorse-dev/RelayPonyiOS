//
//  WanSpool.swift
//  RelayPonyKit
//
//  Disk spool for one inbound WAN transfer, the iOS twin of the Android WanSpool. Replaces the
//  in-memory buffer 2.0 used, so a WAN receive no longer needs the whole serialized session in RAM
//  (4.0 P0, audit 2.5 on the WAN path). The spool holds the serialized session exactly as sent
//  (HELLO, age-encrypted MANIFEST and bodies), so it is ciphertext at rest. Session.receive then
//  decodes it from disk with the usual TransferLimits, and the caller deletes it afterwards.
//

import Foundation

public final class WanSpool: @unchecked Sendable {

    public let url: URL
    private let handle: FileHandle
    private let limits: TransferLimits
    private let maxBytes: Int64
    private let lock = NSLock()
    private var sinceSpaceCheck: Int64 = 0
    private var closed = false
    public private(set) var size: Int64 = 0

    public static var defaultDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("relaypony-wan-spool", isDirectory: true)
    }

    public init(directory: URL = WanSpool.defaultDirectory, limits: TransferLimits) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("rx-\(UUID().uuidString).spool")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw SessionError.fileIO("cannot create a spool file")
        }
        handle = try FileHandle(forWritingTo: url)
        self.limits = limits
        maxBytes = TransferLimits.maxCipherBytes(forPlain: limits.maxTransferBytes)
    }

    /// Appends `data`. Throws TransferLimitError when a ceiling is crossed; the caller then discards.
    public func write(_ data: Data) throws {
        lock.lock(); defer { lock.unlock() }
        let n = Int64(data.count)
        if size + n > maxBytes { throw TransferLimitError.tooLarge("internet transfer over \(maxBytes) bytes") }
        sinceSpaceCheck += n
        if sinceSpaceCheck >= TransferLimits.freeSpaceRecheckBytes {
            sinceSpaceCheck = 0
            try limits.checkSpace(adding: n)
        }
        try handle.write(contentsOf: data)
        size += n
    }

    /// Closes the spool and returns its file, ready to decode.
    public func finish() throws -> URL {
        lock.lock(); defer { lock.unlock() }
        if !closed { try handle.close(); closed = true }
        return url
    }

    /// Closes and deletes the spool. Safe to call more than once.
    public func discard() {
        lock.lock(); defer { lock.unlock() }
        if !closed { try? handle.close(); closed = true }
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes spools left over from a crash or a killed app. Call once at startup.
    public static func sweep(directory: URL = WanSpool.defaultDirectory) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for item in items where item.pathExtension == "spool" { try? fm.removeItem(at: item) }
    }
}

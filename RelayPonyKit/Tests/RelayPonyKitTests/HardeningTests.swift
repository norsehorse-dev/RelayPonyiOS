//
//  HardeningTests.swift
//  RelayPonyKitTests
//
//  4.0 P0: frame caps (audit 2.1), filename hygiene (2.3), receive ceilings and cleanup (2.5),
//  and the WAN disk spool. Mirrors the Android WireCodecTests / FileNamesTests /
//  TransferLimitsTests / WanSpoolTests additions.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

private final class CollectingSink: FileSink {
    let directory: URL
    private(set) var handedOut: [URL] = []

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("rp-hard-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func makeDestinationURL(for entry: FileEntry) throws -> URL {
        let url = directory.appendingPathComponent(FileNames.sanitize(entry.name))
        handedOut.append(url)
        return url
    }

    func didReceive(_ entry: FileEntry, at url: URL) throws {}
}

final class HardeningTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("rp-hard-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func wire(_ files: [(String, Data, Int64?)], to identity: X25519Identity) throws -> Data {
        let recipient = try X25519Recipient(ageRecipient: identity.ageRecipient)
        let outgoing = try files.map { name, data, declared -> OutgoingFile in
            let url = scratch.appendingPathComponent(name)
            try data.write(to: url)
            return OutgoingFile(name: name, mime: "application/octet-stream",
                                size: declared ?? Int64(data.count), url: url)
        }
        return try MemStream.write { out in
            try Session.send(recipients: [recipient], deviceName: "dev",
                             senderRecipientHandle: identity.ageRecipient, files: outgoing, out: out)
        }
    }

    private func u32Frame(type: UInt8, length: UInt32) -> Data {
        Data([type, UInt8(length >> 24 & 0xff), UInt8(length >> 16 & 0xff), UInt8(length >> 8 & 0xff), UInt8(length & 0xff)])
    }

    // MARK: 2.1 frame caps

    func testReadFrame_rejectsOversizedLengthBeforeAllocating() {
        let bytes = u32Frame(type: WireProtocol.fileChunk, length: UInt32(WireProtocol.maxFramePayload + 1))
        XCTAssertThrowsError(try WireProtocol.readFrame(MemStream.reader(bytes)))
        let huge = u32Frame(type: WireProtocol.fileChunk, length: UInt32.max)
        XCTAssertThrowsError(try WireProtocol.readFrame(MemStream.reader(huge)))
    }

    func testReadFrame_acceptsExactlyTheCap() throws {
        let payload = Data(count: WireProtocol.maxFramePayload)
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.fileChunk, payload: payload)
        }
        let frame = try XCTUnwrap(try WireProtocol.readFrame(MemStream.reader(wire)))
        XCTAssertEqual(frame.payload.count, WireProtocol.maxFramePayload)
    }

    func testManifest_getsTheLargerCap() throws {
        let payload = Data(count: WireProtocol.maxFramePayload + 1)
        let wire = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.manifest, payload: payload)
        }
        XCTAssertNotNil(try WireProtocol.readFrame(MemStream.reader(wire)))
        let over = u32Frame(type: WireProtocol.manifest, length: UInt32(WireProtocol.maxManifestPayload + 1))
        XCTAssertThrowsError(try WireProtocol.readFrame(MemStream.reader(over)))
    }

    func testWriteFrame_refusesOversizedPayload() {
        XCTAssertThrowsError(try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.fileChunk, payload: Data(count: WireProtocol.maxFramePayload + 1))
        })
    }

    // MARK: 2.3 file names

    func testFileNames_capsAndControlCharacters() {
        XCTAssertEqual(FileNames.sanitize("a\u{7f}b"), "a_b")
        let long = FileNames.sanitize(String(repeating: "a", count: 400) + ".jpg")
        XCTAssertTrue(long.hasSuffix(".jpg"))
        XCTAssertLessThanOrEqual(long.utf8.count, FileNames.maxNameBytes)
        let multi = FileNames.sanitize(String(repeating: "\u{e9}", count: 300) + ".txt")
        XCTAssertTrue(multi.hasSuffix(".txt"))
        XCTAssertLessThanOrEqual(multi.utf8.count, FileNames.maxNameBytes)
        for raw in ["../../../../x", "/etc/passwd", "..\\..\\boot.ini", "\u{0}../x", "./.", "dir/"] {
            let out = FileNames.sanitize(raw)
            XCTAssertFalse(out.contains("/"), raw)
            XCTAssertFalse(out.contains("\\"), raw)
            XCTAssertFalse(out == "." || out == "..", raw)
        }
    }

    // MARK: 2.5 receive ceilings

    func testWithinLimits_succeeds() throws {
        let id = X25519Identity.generate()
        let w = try wire([("a.bin", MemStream.randomData(100_000), nil)], to: id)
        let sink = CollectingSink()
        _ = try Session.receive(identity: id, input: MemStream.reader(w), sink: sink,
                                limits: TransferLimits(maxFileBytes: 100_000, maxTransferBytes: 100_000))
        XCTAssertEqual(try Data(contentsOf: sink.handedOut[0]).count, 100_000)
    }

    func testDeclaredSizeIsNotTrusted_andPartialFilesAreRemoved() throws {
        // The manifest declares 10 bytes for liar.bin; the body carries 50,000. The cap trips on
        // the real bytes, and every file the receive created (ok.bin too) is gone afterwards.
        let id = X25519Identity.generate()
        let w = try wire([("ok.bin", MemStream.randomData(10), nil),
                          ("liar.bin", MemStream.randomData(50_000), 10)], to: id)
        let sink = CollectingSink()
        let limits = TransferLimits(maxFileBytes: 20_000)
        XCTAssertThrowsError(try Session.receive(identity: id, input: MemStream.reader(w), sink: sink, limits: limits))
        XCTAssertEqual(sink.handedOut.count, 2)
        for url in sink.handedOut {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent)
        }
    }

    func testDeclaredTotalOverFreeSpace_refusedBeforeAnyWrite() throws {
        let id = X25519Identity.generate()
        let w = try wire([("a.bin", MemStream.randomData(1_000), nil)], to: id)
        let sink = CollectingSink()
        let limits = TransferLimits(freeSpaceMarginBytes: 500, freeBytes: { 1_200 })
        XCTAssertThrowsError(try Session.receive(identity: id, input: MemStream.reader(w), sink: sink, limits: limits))
        XCTAssertTrue(sink.handedOut.isEmpty)
    }

    func testManifestRejections() {
        let tooMany = Manifest(files: (0...WireProtocol.maxManifestEntries).map { FileEntry(name: "f\($0)", size: 0, mime: "x") })
        XCTAssertThrowsError(try TransferLimits().checkManifest(tooMany))
        XCTAssertThrowsError(try TransferLimits().checkManifest(Manifest(files: [FileEntry(name: "f", size: -1, mime: "x")])))
        XCTAssertThrowsError(try TransferLimits().checkManifest(Manifest(files: [FileEntry(name: "f", size: TransferLimits.maxFileBytes + 1, mime: "x")])))
        let overTotal = Manifest(files: (0..<5).map { FileEntry(name: "f\($0)", size: TransferLimits.maxFileBytes, mime: "x") })
        XCTAssertThrowsError(try TransferLimits().checkManifest(overTotal))
    }

    // MARK: WAN spool

    func testSpool_writesAndReadsBack() throws {
        let dir = scratch.appendingPathComponent("spool")
        let spool = try WanSpool(directory: dir, limits: .default)
        let a = MemStream.randomData(70_000), b = Data([7, 7, 7])
        try spool.write(a); try spool.write(b)
        let url = try spool.finish()
        XCTAssertEqual(try Data(contentsOf: url), a + b)
        XCTAssertEqual(spool.size, 70_003)
    }

    func testSpool_capTripsAndDiscardDeletes() throws {
        let dir = scratch.appendingPathComponent("spool")
        let spool = try WanSpool(directory: dir, limits: TransferLimits(maxTransferBytes: 0))
        let cap = Int(TransferLimits.maxCipherBytes(forPlain: 0))
        XCTAssertThrowsError(try spool.write(Data(count: cap + 1)))
        spool.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.url.path))
    }

    func testSpool_sweepRemovesLeftoversOnly() throws {
        let dir = scratch.appendingPathComponent("sweep")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("rx-1.spool"))
        try Data([1]).write(to: dir.appendingPathComponent("keep.txt"))
        WanSpool.sweep(directory: dir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("rx-1.spool").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("keep.txt").path))
    }
}

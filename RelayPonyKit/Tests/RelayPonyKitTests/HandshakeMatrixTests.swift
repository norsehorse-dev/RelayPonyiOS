//
//  HandshakeMatrixTests.swift
//  RelayPonyKitTests
//
//  Phase 21 (B2): the four-way handshake matrix — v1/v2 sender x v1/v2 receiver — run as a real
//  interactive session over a bidirectional in-memory pipe on two threads. Proves two things at
//  once: files round-trip byte-for-byte in every combination, and the negotiated version is what
//  the rules say (2 only when both sides are v2, else the frozen v1 monologue).
//
//  Modeling the combos faithfully: a build is "v2" iff its transport wiring provides a reverse
//  channel. The sender additionally learns the peer's advertised max wire from discovery — so it
//  is handed peerMaxWire = 2 only when the receiver is a v2 build. A v1 build has no reverse
//  channel, which is the real gate that keeps it on the v1 monologue.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

/// A thread-safe byte FIFO with a blocking read and an EOF-on-close, i.e. one direction of a pipe.
private final class PipeChannel: @unchecked Sendable {
    private let cond = NSCondition()
    private var buffer = Data()
    private var closed = false

    func write(_ data: Data) {
        cond.lock(); buffer.append(data); cond.signal(); cond.unlock()
    }

    func close() {
        cond.lock(); closed = true; cond.broadcast(); cond.unlock()
    }

    /// Block until at least one byte is available or the channel is closed; empty Data == EOF.
    func read(maxLength: Int) -> Data {
        cond.lock(); defer { cond.unlock() }
        while buffer.isEmpty && !closed { cond.wait() }
        if buffer.isEmpty { return Data() }
        let n = min(maxLength, buffer.count)
        let out = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        return out
    }
}

/// One endpoint of a bidirectional pipe: reads from `inbound`, writes to `outbound`. Being both a
/// ByteReader and a ByteWriter over one object mirrors the real NWConnectionTransport.
private final class PipeEndpoint: ByteReader, ByteWriter, @unchecked Sendable {
    let inbound: PipeChannel
    let outbound: PipeChannel
    init(inbound: PipeChannel, outbound: PipeChannel) {
        self.inbound = inbound
        self.outbound = outbound
    }
    func read(maxLength: Int) throws -> Data { inbound.read(maxLength: maxLength) }
    func write(_ data: Data) throws { outbound.write(data) }
}

private final class CollectingSink: FileSink, @unchecked Sendable {
    let directory: URL
    private(set) var destinations: [String: URL] = [:]
    init() {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-hs-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    func makeDestinationURL(for entry: FileEntry) throws -> URL {
        directory.appendingPathComponent(FileNames.sanitize(entry.name))
    }
    func didReceive(_ entry: FileEntry, at url: URL) throws { destinations[entry.name] = url }
    func data(forName name: String) -> Data {
        guard let url = destinations[name], let d = try? Data(contentsOf: url) else { return Data() }
        return d
    }
}

/// A mutable value shared across the sender/receiver threads and read after they finish.
private final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

final class HandshakeMatrixTests: XCTestCase {

    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("rp-hs-out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    private func bytesOf(_ count: Int) -> Data { Data((0..<count).map { UInt8($0 % 256) }) }

    func testMatrix_v1v1() throws { try runCombo(senderV2: false, receiverV2: false) }
    func testMatrix_v1sender_v2receiver() throws { try runCombo(senderV2: false, receiverV2: true) }
    func testMatrix_v2sender_v1receiver() throws { try runCombo(senderV2: true, receiverV2: false) }
    func testMatrix_v2v2() throws { try runCombo(senderV2: true, receiverV2: true) }

    private func runCombo(senderV2: Bool, receiverV2: Bool) throws {
        let identity = X25519Identity.generate()
        let handle = identity.ageRecipient
        let recipient = try X25519Recipient(ageRecipient: handle)

        let contents: [(String, Data)] = [
            ("empty.bin", Data()),
            ("big.bin", bytesOf(200_000)),        // multi-chunk
            ("edge.bin", bytesOf(65_536)),        // exact chunk boundary
        ]
        let files = try contents.map { name, data -> OutgoingFile in
            let url = scratch.appendingPathComponent(name)
            try data.write(to: url)
            return OutgoingFile(name: name, mime: "application/octet-stream", size: Int64(data.count), url: url)
        }

        let s2r = PipeChannel()   // sender -> receiver
        let r2s = PipeChannel()   // receiver -> sender
        let senderEnd = PipeEndpoint(inbound: r2s, outbound: s2r)
        let receiverEnd = PipeEndpoint(inbound: s2r, outbound: r2s)

        let sink = CollectingSink()
        let receiverVersion = Box(0)
        let senderVersion = Box(0)
        let receiveError = Box<Error?>(nil)
        let receiveDone = expectation(description: "receive completed")

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                _ = try Session.receive(
                    identity: identity,
                    input: receiverEnd,
                    sink: sink,
                    reverseOut: receiverV2 ? receiverEnd : nil,   // a v1 build has no reverse channel
                    deviceName: "Receiver",
                    recipientHandle: handle,
                    onNegotiated: { version, _ in receiverVersion.value = version }
                )
            } catch {
                receiveError.value = error
            }
            receiveDone.fulfill()
        }

        try Session.send(
            recipients: [recipient],
            deviceName: "Sender",
            senderRecipientHandle: "age1sender",
            files: files,
            out: senderEnd,
            peerMaxWire: receiverV2 ? 2 : 1,               // what the sender learned from discovery
            reverseIn: senderV2 ? senderEnd : nil,          // a v1 build has no reverse channel
            onNegotiated: { version, _ in senderVersion.value = version }
        )

        wait(for: [receiveDone], timeout: 10)
        s2r.close(); r2s.close()

        if let error = receiveError.value {
            return XCTFail("receive failed for (senderV2:\(senderV2), receiverV2:\(receiverV2)): \(error)")
        }

        let expectedVersion = (senderV2 && receiverV2) ? 2 : 1
        XCTAssertEqual(senderVersion.value, expectedVersion, "sender version")
        XCTAssertEqual(receiverVersion.value, expectedVersion, "receiver version")
        for (name, data) in contents {
            XCTAssertEqual(sink.data(forName: name), data, "file \(name) mismatch in combo (\(senderV2),\(receiverV2))")
        }
    }
}

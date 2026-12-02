//
//  IdentityBackupPqTests.swift
//  RelayPonyKitTests
//
//  5.0: backup format 2 carries the post-quantum identity and each pair's key exchange state, is
//  written at scrypt work factor 16, and format 1 backups still import. Mirrors the Android
//  IdentityBackupPqTests.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

final class IdentityBackupPqTests: XCTestCase {
    private let secret = "AGE-SECRET-KEY-1QYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQS3290GG"
    private let handle = "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72"
    private let other = "age1p4uevq8kl7hw9cfpu6u00gzace58fdgakvgz6rt377v6p895c3ss5ae3ad"
    private var devices: [PinnedDevice] { [PinnedDevice(recipientHandle: handle, name: "Tablet", pinnedAtEpochMs: 1)] }

    private func scryptLine(_ file: Data) -> String {
        let text = String(decoding: file.prefix(400), as: UTF8.self)
        return text.components(separatedBy: "\n").first { $0.hasPrefix("-> scrypt ") } ?? ""
    }

    func testFormatAndWorkFactor() throws {
        XCTAssertEqual(IdentityBackup.formatVersion, 2)
        XCTAssertEqual(IdentityBackup.scryptWorkFactor, 16)
        let identity = try IdentityBackup.export(passphrase: "pw", identitySecret: secret, devices: devices)
        XCTAssertEqual(scryptLine(identity).components(separatedBy: " ").last, "16")
        let addresses = try IdentityBackup.exportAddresses(passphrase: "pw", devices: devices)
        XCTAssertEqual(scryptLine(addresses).components(separatedBy: " ").last, "16")
        XCTAssertEqual(try IdentityBackup.importAddresses(passphrase: "pw", data: addresses).count, 1)
    }

    func testPostQuantumIdentityAndPeerStateSurvive() throws {
        let pq = try PqIdentity(seed: Data((0..<32).map { UInt8($0 + 3) }))
        let record = PqPeer(ssOut: Data(repeating: 1, count: 32), ssIn: Data(repeating: 2, count: 32),
                            confirmed: true, sentAtMs: 5, lastAtMs: 6).encode()
        let two = devices + [PinnedDevice(recipientHandle: other, name: "Laptop", pinnedAtEpochMs: 2)]
        let file = try IdentityBackup.export(passphrase: "pw", identitySecret: secret, devices: two,
                                             pqIdentitySecret: pq.secretString,
                                             pqPeers: [handle: record, other: "not a record"])
        let back = try IdentityBackup.importBackup(passphrase: "pw", data: file)
        XCTAssertEqual(back.identitySecret, secret)
        XCTAssertEqual(back.pqIdentitySecret, pq.secretString)
        XCTAssertEqual(back.pqPeers, [handle: record])
        XCTAssertEqual(back.devices.count, 2)
    }

    func testFormatOneBackupImportsWithNoPostQuantumIdentity() throws {
        // Exactly what 4.x wrote: version 1, work factor 18, no pqIdentity field.
        let v1 = #"{"version":1,"identity":"\#(secret)","devices":[{"handle":"\#(handle)","name":"Tablet","pinnedAtEpochMs":1}]}"#
        let file = try Age.encrypt(plaintext: Data(v1.utf8), passphrase: "pw", workFactor: 18)
        let back = try IdentityBackup.importBackup(passphrase: "pw", data: file)
        XCTAssertEqual(back.identitySecret, secret)
        XCTAssertNil(back.pqIdentitySecret)
        XCTAssertTrue(back.pqPeers.isEmpty)
        XCTAssertEqual(back.devices.first?.recipientHandle, handle)
    }

    func testUnreadablePostQuantumIdentityIsDroppedNotFatal() throws {
        // Also how the Android writer spells an absent field: an explicit null.
        let bad = #"{"version":2,"identity":"\#(secret)","pqIdentity":"AGE-SECRET-KEY-PQ-1NOTAKEY","inboxId":null,"devices":[{"handle":"\#(handle)","name":"Tablet","pinnedAtEpochMs":1,"pq":null}]}"#
        let file = try Age.encrypt(plaintext: Data(bad.utf8), passphrase: "pw", workFactor: 16)
        let back = try IdentityBackup.importBackup(passphrase: "pw", data: file)
        XCTAssertEqual(back.identitySecret, secret)
        XCTAssertNil(back.pqIdentitySecret)
        XCTAssertTrue(back.pqPeers.isEmpty)
    }

    func testPeerRecordRoundTrips() {
        XCTAssertEqual(PqPeer.decode(PqPeer().encode()), PqPeer())
        let full = PqPeer(peerPq: Data(repeating: 7, count: 1216), ctOut: Data(repeating: 8, count: 1120),
                          ssOut: Data(repeating: 1, count: 32), ssIn: Data(repeating: 2, count: 32),
                          confirmed: true, sentAtMs: 10, lastAtMs: 20)
        XCTAssertEqual(PqPeer.decode(full.encode()), full)
        XCTAssertNil(PqPeer.decode("nope"))
        XCTAssertNil(PqPeer.decode("2||||0|0|0|0"))
        XCTAssertNil(PqPeer.decode("1|AAAA||||0|0|0"))          // a public key of the wrong size
    }
}

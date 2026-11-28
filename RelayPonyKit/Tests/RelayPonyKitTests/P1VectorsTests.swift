//
//  P1VectorsTests.swift
//  RelayPonyKitTests
//
//  Protocol v3 vectors. Expected values come from vectors/gen_p1_vectors.py, an independent Python
//  implementation; the Android suite asserts the same values.
//

import XCTest
import CryptoKit
import AgePonyCore
@testable import RelayPonyKit

final class P1VectorsTests: XCTestCase {

    private func hex(_ s: String) -> Data {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
        return d
    }

    private let scalarA = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    private let scalarB = "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201"
    private let handleA = "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72"
    private let handleB = "age1p4uevq8kl7hw9cfpu6u00gzace58fdgakvgz6rt377v6p895c3ss5ae3ad"
    private var nonceA: Data { Data((0..<16).map { UInt8($0) }) }
    private var nonceB: Data { Data((0..<16).map { UInt8($0 + 0x10) }) }
    private var inboxA: String { B64u.encode(Data((0..<32).map { UInt8($0 + 0x40) })) }
    private var inboxB: String { B64u.encode(Data((0..<32).map { UInt8($0 + 0x60) })) }

    func testB64u() {
        XCTAssertEqual(B64u.encode(nonceA), "AAECAwQFBgcICQoLDA0ODw")
        XCTAssertEqual(inboxA, "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8")
        for n in 0...40 {
            let b = Data((0..<n).map { UInt8(truncatingIfNeeded: $0 * 37) })
            XCTAssertEqual(B64u.decode(B64u.encode(b)), b)
        }
        XCTAssertNil(B64u.decode("ab+c"))
        XCTAssertNil(B64u.decode("A"))
    }

    func testSasV2() {
        XCTAssertEqual(SignalBlob.hex(SasV2.digest(handleA: handleA, handleB: handleB, nonceA: nonceA, nonceB: nonceB)),
                       "1b65b27995fee5587d8e4faad1b6d3b2dae87bc2c78f06193b4282a297490b85")
        XCTAssertEqual(SasV2.code(handleA: handleA, handleB: handleB, nonceA: nonceA, nonceB: nonceB), "49127512")
        XCTAssertEqual(SasV2.code(handleA: handleB, handleB: handleA, nonceA: nonceA, nonceB: nonceB), "49127512")
        XCTAssertEqual(SasV2.code(handleA: handleA, handleB: handleB, nonceA: nonceB, nonceB: nonceA), "11621758")
        XCTAssertEqual(SasV2.display("49127512"), "4912 7512")
    }

    func testQrV2() throws {
        let def = "RP2|01|\(handleA)|Test+Phone+8|AAECAwQFBgcICQoLDA0ODw|\(inboxA)|"
        let custom = "RP2|01|\(handleA)|Test+Phone+8|AAECAwQFBgcICQoLDA0ODw|\(inboxA)|https%3A%2F%2Frelay.example.com"
        XCTAssertEqual(try QrPayloadV2(recipientHandle: handleA, deviceName: "Test Phone 8", pairNonce: nonceA, inboxId: inboxA).encode(), def)
        XCTAssertEqual(try QrPayloadV2(recipientHandle: handleA, deviceName: "Test Phone 8", pairNonce: nonceA, inboxId: inboxA,
                                       relay: "https://relay.example.com").encode(), custom)
        XCTAssertEqual(try QrPayloadV2.decode(custom).relay, "https://relay.example.com")
        if case .v2 = try ScannedQr.decode(def) {} else { XCTFail("expected v2") }
        if case .v1 = try ScannedQr.decode("RP1|01|\(handleA)|Old+Phone") {} else { XCTFail("expected v1") }
        XCTAssertThrowsError(try QrPayloadV2.decode(def + "|extra"))
    }

    func testPairRequest() throws {
        let req = PairMessages.PairRequest(handle: handleB, name: "Test Tablet", inboxId: inboxB, relay: "", nonceA: nonceA, nonceB: nonceB)
        let ref = "RPQ1|\(handleB)|Test+Tablet|YGFiY2RlZmdoaWprbG1ub3BxcnN0dXZ3eHl6e3x9fn8||AAECAwQFBgcICQoLDA0ODw|EBESExQVFhcYGRobHB0eHw"
        XCTAssertEqual(req.encode(), ref)
        XCTAssertEqual(try PairMessages.PairRequest.decode(ref), req)
    }

    func testPairAck() throws {
        let ack = PairMessages.PairAck(handleA: handleA, handleB: handleB, nonceB: nonceB, ok: true)
        let plain = try PairMessages.encodeAck(ack, myScalar: hex(scalarA))
        XCTAssertEqual(plain, "RPA1|\(handleA)|\(handleB)|EBESExQVFhcYGRobHB0eHw|ok|16c3a2410c017f6d47fde64bcc81ca628bdc4683a4fa71abca25a8c3492023d5")
        XCTAssertEqual(try PairMessages.decodeAck(plain, myScalar: hex(scalarB), myHandle: handleB, expectedA: handleA), ack)
        XCTAssertThrowsError(try PairMessages.decodeAck(plain.replacingOccurrences(of: "|ok|", with: "|no|"),
                                                        myScalar: hex(scalarB), myHandle: handleB, expectedA: handleA))
    }

    func testInboxAnnouncement() throws {
        let a = PairMessages.InboxAnnouncement(from: handleA, to: handleB, inboxId: inboxA, relay: "https://relay.example.com")
        let plain = try PairMessages.encodeInbox(a, myScalar: hex(scalarA))
        XCTAssertEqual(plain, a.body + "|f3f5122ada357225ab6649b1210b46500ccd58007bc8379c6e9c82c1ea2f7f64")
        XCTAssertEqual(try PairMessages.decodeInbox(plain, myScalar: hex(scalarB), myHandle: handleB), a)
        XCTAssertThrowsError(try PairMessages.decodeInbox(plain.replacingOccurrences(of: inboxA, with: inboxB),
                                                          myScalar: hex(scalarB), myHandle: handleB))
    }

    func testUnpairNotice() throws {
        let u = PairMessages.Unpair(from: handleA, to: handleB, atMs: 1_791_000_000_000)
        let plain = try PairMessages.encodeUnpair(u, myScalar: hex(scalarA))
        XCTAssertEqual(plain, "RPU1|\(handleA)|\(handleB)|1791000000000|6b4691e04a38ef8a9c2d28a6807d505fd39d97b118a18d70f7cf4e1650efcd30")
        XCTAssertEqual(PairMessages.kind(of: plain), .unpair)
        XCTAssertEqual(try PairMessages.decodeUnpair(plain, myScalar: hex(scalarB), myHandle: handleB), u)
        // Move the time forward without the key: the tag no longer verifies.
        XCTAssertThrowsError(try PairMessages.decodeUnpair(plain.replacingOccurrences(of: "|1791000000000|", with: "|1791000000001|"),
                                                           myScalar: hex(scalarB), myHandle: handleB))
        // Addressed to someone else.
        XCTAssertThrowsError(try PairMessages.decodeUnpair(plain, myScalar: hex(scalarB), myHandle: handleA))
    }
}

final class PairingFlowTests: XCTestCase {

    private struct Dev {
        let identity = X25519Identity.generate()
        var handle: String { identity.ageRecipient }
        var scalar: Data { identity.privateKey }
        let inbox = InboxIds.generate()
    }

    func testFullMutualPairing_overSealedMessages() throws {
        let a = Dev(), b = Dev()
        let shower = PairingFlow.Shower(), scanner = PairingFlow.Scanner()
        let qrText = try shower.newQr(handle: a.handle, name: "Phone A", inboxId: a.inbox, relay: "", nowMs: 1_000).encode()
        guard case .v2(let qr) = try ScannedQr.decode(qrText) else { return XCTFail("expected v2") }

        let (req, outstanding) = try scanner.request(qr: qr, myHandle: b.handle, myName: "Phone B", myInbox: b.inbox, myRelay: "", nowMs: 2_000)
        let sealedReq = try PairMessages.seal(toHandle: qr.recipientHandle, plain: req.encode())
        let plainReq = try PairMessages.open(sealedReq, identity: a.identity)
        XCTAssertEqual(PairMessages.kind(of: plainReq), .pairRequest)
        let pending = try XCTUnwrap(shower.accept(try PairMessages.PairRequest.decode(plainReq), myHandle: a.handle, nowMs: 3_000))
        XCTAssertEqual(pending.code, outstanding.code)

        let ackPlain = try PairMessages.encodeAck(.init(handleA: a.handle, handleB: b.handle, nonceB: pending.request.nonceB, ok: true), myScalar: a.scalar)
        let sealedAck = try PairMessages.seal(toHandle: pending.request.handle, plain: ackPlain)
        let ack = try PairMessages.decodeAck(try PairMessages.open(sealedAck, identity: b.identity),
                                             myScalar: b.scalar, myHandle: b.handle, expectedA: qr.recipientHandle)
        let done = try XCTUnwrap(scanner.complete(ack, nowMs: 4_000))
        XCTAssertEqual(done.qr.inboxId, a.inbox)
    }

    func testNonceIsSingleUse_andAnAttackersCodeDiffers() throws {
        let a = Dev(), b = Dev(), m = Dev()
        let shower = PairingFlow.Shower()
        let qr = shower.newQr(handle: a.handle, name: "A", inboxId: a.inbox, relay: "", nowMs: 0)
        let (attack, _) = try PairingFlow.Scanner().request(qr: qr, myHandle: m.handle, myName: "M", myInbox: m.inbox, myRelay: "", nowMs: 10)
        let (real, realOut) = try PairingFlow.Scanner().request(qr: qr, myHandle: b.handle, myName: "B", myInbox: b.inbox, myRelay: "", nowMs: 20)
        let pending = try XCTUnwrap(shower.accept(attack, myHandle: a.handle, nowMs: 30))
        XCTAssertNotEqual(pending.code, realOut.code)
        XCTAssertNil(shower.accept(real, myHandle: a.handle, nowMs: 40))
    }

    func testStaleOrRetiredQrIsRefused() throws {
        let a = Dev(), b = Dev()
        let shower = PairingFlow.Shower()
        let old = shower.newQr(handle: a.handle, name: "A", inboxId: a.inbox, relay: "", nowMs: 0)
        let (stale, _) = try PairingFlow.Scanner().request(qr: old, myHandle: b.handle, myName: "B", myInbox: b.inbox, myRelay: "", nowMs: 0)
        XCTAssertNil(shower.accept(stale, myHandle: a.handle, nowMs: PairingFlow.validityMs + 1))
        _ = shower.newQr(handle: a.handle, name: "A", inboxId: a.inbox, relay: "", nowMs: 100)
        XCTAssertNil(shower.accept(stale, myHandle: a.handle, nowMs: 200))
        XCTAssertEqual(shower.remainingMs(nowMs: 200), PairingFlow.validityMs - 100)
    }

    func testForgedAckIsRefused() throws {
        let a = Dev(), b = Dev(), m = Dev()
        let qr = PairingFlow.Shower().newQr(handle: a.handle, name: "A", inboxId: a.inbox, relay: "", nowMs: 0)
        let scanner = PairingFlow.Scanner()
        let (req, _) = try scanner.request(qr: qr, myHandle: b.handle, myName: "B", myInbox: b.inbox, myRelay: "", nowMs: 0)
        let forged = try PairMessages.encodeAck(.init(handleA: m.handle, handleB: b.handle, nonceB: req.nonceB, ok: true), myScalar: m.scalar)
            .replacingOccurrences(of: m.handle, with: a.handle)
        XCTAssertThrowsError(try PairMessages.decodeAck(forged, myScalar: b.scalar, myHandle: b.handle, expectedA: a.handle))
        XCTAssertNil(scanner.complete(.init(handleA: a.handle, handleB: b.handle, nonceB: Data(count: 16), ok: true), nowMs: 10))
    }
}

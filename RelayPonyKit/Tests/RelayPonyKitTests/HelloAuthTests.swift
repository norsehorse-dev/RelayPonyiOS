//
//  HelloAuthTests.swift
//  RelayPonyKitTests
//
//  Authenticated HELLO and paired-only receive (PROTOCOL_v3.md section 9). The vector comes from
//  vectors/gen_p1_vectors.py; the Android HelloAuthTests assert the same bytes.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

final class HelloAuthTests: XCTestCase {
    private func hex(_ s: String) -> Data {
        var d = Data()
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            d.append(UInt8(s[i..<j], radix: 16)!)
            i = j
        }
        return d
    }
    private func hexOf(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private let scalarA = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    private let scalarB = "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201"
    private let handleA = "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72"
    private let handleB = "age1p4uevq8kl7hw9cfpu6u00gzace58fdgakvgz6rt377v6p895c3ss5ae3ad"
    private let at: Int64 = 1_791_000_000_000
    private let body = "0201000c546573742050686f6e652038003e616765317137336865307135797a6675336436346d736433703672766b736e72776a6b3364323539386d67746d6c717439777264723337713276726e373200020000"
    private let tail = "52504831000001a0ffeb3600bf4a86a86d61ad8492730529a0f0379070a491816849126a0dc78598c94196a0"

    private func signedHello() throws -> Data {
        let scalar = hex(scalarA), a = handleA, b = handleB, t = at
        let frame = try MemStream.write { out in
            try WireProtocol.writeHelloV2(out, schemeId: 0x01, deviceName: "Test Phone 8", recipientHandle: a, caps: 0) { body in
                (try? HelloAuth.tail(myScalar: scalar, myHandle: a, peerHandle: b, body: body, timeMs: t)) ?? Data()
            }
        }
        return frame
    }

    func testTail_matchesReference_andVerifiesOnB() throws {
        let frame = try signedHello()
        let payload = frame.subdata(in: 5..<frame.count)
        XCTAssertEqual(hexOf(payload), body + tail)

        let hello = try WireProtocol.parseHello(payload)
        XCTAssertEqual(hello.deviceName, "Test Phone 8")
        XCTAssertEqual(hello.recipientHandle, handleA)
        let auth = try XCTUnwrap(hello.auth)
        XCTAssertEqual(auth.timeMs, at)
        XCTAssertEqual(auth.body, hex(body))
        XCTAssertTrue(HelloAuth.verify(myScalar: hex(scalarB), myHandle: handleB, claimedHandle: handleA, auth: auth, nowMs: at + 60_000))
        XCTAssertFalse(HelloAuth.verify(myScalar: hex(scalarB), myHandle: handleB, claimedHandle: handleA, auth: auth,
                                        nowMs: at + HelloAuth.maxSkewMs + 1))
        XCTAssertFalse(HelloAuth.verify(myScalar: hex(scalarB), myHandle: handleB, claimedHandle: handleB, auth: auth, nowMs: at))
    }

    func testTamperedName_failsVerification() throws {
        var payload = try signedHello()
        payload = payload.subdata(in: 5..<payload.count)
        payload[6] = UInt8(ascii: "X")
        let auth = try XCTUnwrap(WireProtocol.parseHello(payload).auth)
        XCTAssertFalse(HelloAuth.verify(myScalar: hex(scalarB), myHandle: handleB, claimedHandle: handleA, auth: auth, nowMs: at))
    }

    func testUntaggedHello_hasNoAuth_andRefusePayloadRoundTrips() throws {
        let frame = try MemStream.write { out in
            try WireProtocol.writeHelloV2(out, schemeId: 0x01, deviceName: "Old Phone", recipientHandle: handleA, caps: 0)
        }
        XCTAssertNil(try WireProtocol.parseHello(frame.subdata(in: 5..<frame.count)).auth)
        XCTAssertEqual(String(decoding: WireProtocol.refusePayload("unpaired"), as: UTF8.self), "RPR1|unpaired")
        XCTAssertEqual(WireProtocol.refuseReason(WireProtocol.refusePayload("unpaired")), "unpaired")
        XCTAssertEqual(WireProtocol.refuseReason(Data("nope".utf8)), "unknown")
    }

    /// The receiver refuses at HELLO and answers REFUSE; a sender reading that answer throws the reason.
    func testRefusal_bothSides() throws {
        let receiver = X25519Identity.generate()
        let hello = try signedHello()
        var answer = Data()
        do {
            _ = try MemStream.write { reverse in
                _ = try Session.receive(
                    identity: receiver,
                    input: MemStream.reader(hello),
                    sink: DiskFileSink(directory: FileManager.default.temporaryDirectory),
                    reverseOut: reverse,
                    gate: { _ in "unpaired" }
                )
            }
            XCTFail("should refuse")
        } catch let e as RefusedError {
            XCTAssertEqual(e.reason, "unpaired")
            XCTAssertEqual(e.senderName, "Test Phone 8")
            XCTAssertEqual(e.senderHandle, handleA)
        }
        answer = try MemStream.write { out in
            try WireProtocol.writeFrame(out, type: WireProtocol.refuse, payload: WireProtocol.refusePayload("unpaired"))
        }

        let recipient = try X25519Recipient(ageRecipient: receiver.ageRecipient)
        XCTAssertThrowsError(try MemStream.write { out in
            try Session.send(recipients: [recipient], deviceName: "Sender", senderRecipientHandle: handleA, files: [],
                             out: out, peerMaxWire: 2, reverseIn: MemStream.reader(answer))
        }) { error in
            XCTAssertEqual((error as? RefusedError)?.reason, "unpaired")
        }
    }
}

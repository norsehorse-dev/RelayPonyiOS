//
//  SealedSignalTests.swift
//  RelayPonyKitTests
//
//  4.0 sealed signaling. The vectors match the Android PeerKeyTests / SealedSignalTests, so the
//  signal MAC key and tag are proven byte-identical across platforms.
//

import XCTest
import CryptoKit
import AgePonyCore
@testable import RelayPonyKit

final class SealedSignalTests: XCTestCase {

    private func hex(_ s: String) -> Data {
        var d = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            d.append(UInt8(s[idx..<next], radix: 16)!)
            idx = next
        }
        return d
    }

    private let scalarA = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    private let scalarB = "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201"
    private let handleA = "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72"
    private let handleB = "age1p4uevq8kl7hw9cfpu6u00gzace58fdgakvgz6rt377v6p895c3ss5ae3ad"
    private let expectedSigK = "385e6c82479be53c8949219b58949684e2b815f6dc96ee8010b7a18088bab9fb"
    private let expectedTag = "104c92838299614b57ddd8c799389bf3ac79979024511d4dd33163933dbe9b2a"

    private func offer(from: String, to: String) -> SignalBlob {
        SignalBlob(kind: .offer, from: from, to: to,
                   sessionNonce: Data((0..<16).map { UInt8($0) }),
                   candidates: ["203.0.113.7:40000", "192.168.1.20:40000"])
    }

    func testSignalMacKey_matchesCrossPlatformVector() throws {
        let kA = try SealedSignal.macKey(myScalar: hex(scalarA), myHandle: handleA, peerHandle: handleB)
        let kB = try SealedSignal.macKey(myScalar: hex(scalarB), myHandle: handleB, peerHandle: handleA)
        XCTAssertEqual(kA.withUnsafeBytes { Data($0) }, hex(expectedSigK))
        XCTAssertEqual(kB.withUnsafeBytes { Data($0) }, hex(expectedSigK))
    }

    func testTag_matchesCrossPlatformVector() throws {
        let inner = SealedSignal.inner(offer(from: handleA, to: handleB))
        XCTAssertEqual(inner, "RPS2|offer|\(handleA)|\(handleB)|000102030405060708090a0b0c0d0e0f|203.0.113.7:40000,192.168.1.20:40000")
        let key = try SealedSignal.macKey(myScalar: hex(scalarA), myHandle: handleA, peerHandle: handleB)
        XCTAssertEqual(SealedSignal.tag(key: key, inner: inner), hex(expectedTag))
    }

    func testSealOpen_roundTrips() throws {
        let a = X25519Identity.generate(), b = X25519Identity.generate()
        let sealed = try SealedSignal.seal(offer(from: a.ageRecipient, to: b.ageRecipient),
                                           myScalar: a.privateKey, myHandle: a.ageRecipient)
        XCTAssertTrue(SealedSignal.isSealed(sealed))
        let opened = try SealedSignal.open(sealed, identity: b, myScalar: b.privateKey, myHandle: b.ageRecipient)
        XCTAssertEqual(opened, offer(from: a.ageRecipient, to: b.ageRecipient))
    }

    func testCandidatesAreNotVisibleInSealedBytes() throws {
        let a = X25519Identity.generate(), b = X25519Identity.generate()
        let sealed = try SealedSignal.seal(offer(from: a.ageRecipient, to: b.ageRecipient),
                                           myScalar: a.privateKey, myHandle: a.ageRecipient)
        let text = String(decoding: sealed, as: UTF8.self)
        XCTAssertFalse(text.contains("203.0.113.7"))
        XCTAssertFalse(text.contains(a.ageRecipient))
    }

    func testOtherDeviceCannotOpen() throws {
        let a = X25519Identity.generate(), b = X25519Identity.generate(), c = X25519Identity.generate()
        let sealed = try SealedSignal.seal(offer(from: a.ageRecipient, to: b.ageRecipient),
                                           myScalar: a.privateKey, myHandle: a.ageRecipient)
        XCTAssertThrowsError(try SealedSignal.open(sealed, identity: c, myScalar: c.privateKey, myHandle: c.ageRecipient))
    }

    func testForgedFromIsRejected() throws {
        // C knows A's and B's public handles, so it can age-encrypt to B and claim to be A, but it
        // can't produce A's tag.
        let a = X25519Identity.generate(), b = X25519Identity.generate(), c = X25519Identity.generate()
        let inner = SealedSignal.inner(offer(from: a.ageRecipient, to: b.ageRecipient))
        let wrongKey = try SealedSignal.macKey(myScalar: c.privateKey, myHandle: c.ageRecipient, peerHandle: b.ageRecipient)
        let plain = inner + "|" + SignalBlob.hex(SealedSignal.tag(key: wrongKey, inner: inner))
        let recipient = try X25519Recipient(ageRecipient: b.ageRecipient)
        let forged = try Age.encrypt(plaintext: Data(plain.utf8), to: [recipient])
        XCTAssertThrowsError(try SealedSignal.open(forged, identity: b, myScalar: b.privateKey, myHandle: b.ageRecipient))
    }

    func testTamperedCiphertextIsRejected() throws {
        let a = X25519Identity.generate(), b = X25519Identity.generate()
        var sealed = try SealedSignal.seal(offer(from: a.ageRecipient, to: b.ageRecipient),
                                           myScalar: a.privateKey, myHandle: a.ageRecipient)
        let i = sealed.index(sealed.endIndex, offsetBy: -5)
        sealed[i] ^= 1
        XCTAssertThrowsError(try SealedSignal.open(sealed, identity: b, myScalar: b.privateKey, myHandle: b.ageRecipient))
    }

    func testPlaintextLegacyBlobIsNotSealed() {
        XCTAssertFalse(SealedSignal.isSealed(Data(offer(from: "age1x", to: "age1y").encode().utf8)))
    }
}

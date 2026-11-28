//
//  SignalBlobTests.swift
//  RelayPonyKitTests
//
//  Cross-platform vector for SignalBlob. The same strings are asserted by the Android SignalBlobTests,
//  so the paste blob a phone shows scans/pastes on the other platform. Deterministic: sessionNonce =
//  bytes 0x00..0x0f, two candidates.
//

import XCTest
@testable import RelayPonyKit

final class SignalBlobTests: XCTestCase {

    private let nonce = Data((0..<16).map { UInt8($0) })
    private let offerString =
        "RPS1|offer|age1aaaa|age1bbbb|000102030405060708090a0b0c0d0e0f|192.168.1.5:51820,203.0.113.9:24170"
    private let iceString = "RPS1|ice|age1aaaa|age1bbbb||203.0.113.9:24171"

    func testOfferEncodesToVector() {
        let b = SignalBlob(kind: .offer, from: "age1aaaa", to: "age1bbbb", sessionNonce: nonce,
                           candidates: ["192.168.1.5:51820", "203.0.113.9:24170"])
        XCTAssertEqual(b.encode(), offerString)
    }

    func testOfferRoundTrips() throws {
        let decoded = try SignalBlob.decode(offerString)
        XCTAssertEqual(decoded.kind, .offer)
        XCTAssertEqual(decoded.from, "age1aaaa")
        XCTAssertEqual(decoded.to, "age1bbbb")
        XCTAssertEqual(decoded.sessionNonce, nonce)
        XCTAssertEqual(decoded.candidates, ["192.168.1.5:51820", "203.0.113.9:24170"])
        XCTAssertEqual(decoded.encode(), offerString)
    }

    func testIceEncodesAndDecodes() throws {
        let b = SignalBlob(kind: .ice, from: "age1aaaa", to: "age1bbbb", candidates: ["203.0.113.9:24171"])
        XCTAssertEqual(b.encode(), iceString)
        let decoded = try SignalBlob.decode(iceString)
        XCTAssertNil(decoded.sessionNonce)
        XCTAssertEqual(decoded.candidates, ["203.0.113.9:24171"])
    }

    func testHighByteNonceHexIsUnsigned() throws {
        let b = SignalBlob(kind: .offer, from: "age1aaaa", to: "age1bbbb",
                           sessionNonce: Data([0xff, 0x00, 0x80, 0x7f]))
        XCTAssertEqual(b.encode(), "RPS1|offer|age1aaaa|age1bbbb|ff00807f|")
        XCTAssertEqual(try SignalBlob.decode(b.encode()).sessionNonce, Data([0xff, 0x00, 0x80, 0x7f]))
    }

    func testRejectsMalformed() {
        XCTAssertThrowsError(try SignalBlob.decode("not a blob"))
        XCTAssertThrowsError(try SignalBlob.decode("RPS1|bogus|a|b||"))
    }
}

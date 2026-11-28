//
//  NegotiationTests.swift
//  RelayPonyKitTests
//
//  Phase 21 (B2): the pure version/capability negotiation rules.
//

import XCTest
@testable import RelayPonyKit

final class NegotiationTests: XCTestCase {

    func testVersion_picksMinFlooredAtOne() {
        XCTAssertEqual(Negotiation.version(localMax: 2, peerMax: 2), 2)
        XCTAssertEqual(Negotiation.version(localMax: 2, peerMax: 1), 1)   // v1 peer
        XCTAssertEqual(Negotiation.version(localMax: 1, peerMax: 2), 1)   // we are the old build
        XCTAssertEqual(Negotiation.version(localMax: 2, peerMax: 0), 1)   // garbage advert -> v1 floor
        XCTAssertEqual(Negotiation.version(localMax: 2, peerMax: 9), 2)   // never above our own max
    }

    func testEffectiveCaps_isIntersection() {
        let a = WireProtocol.Caps.wantAckFlow | WireProtocol.Caps.resume
        let b = WireProtocol.Caps.wantAckFlow | WireProtocol.Caps.sha256
        XCTAssertEqual(Negotiation.effectiveCaps(a, b), WireProtocol.Caps.wantAckFlow)
        XCTAssertEqual(Negotiation.effectiveCaps(0, a), 0)
        XCTAssertEqual(Negotiation.effectiveCaps(a, a), a)
    }
}

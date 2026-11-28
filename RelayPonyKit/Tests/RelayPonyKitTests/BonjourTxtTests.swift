//
//  BonjourTxtTests.swift
//  RelayPonyKitTests
//
//  Phase 16: the discovery TXT record helpers. Pure-dictionary tests — no network — covering the
//  keys both platforms share (`name`, `rcpt`) and the new `mw` (max wire version) key, including
//  the default when a v1.x peer advertises nothing.
//

import XCTest
@testable import RelayPonyKit

final class BonjourTxtTests: XCTestCase {

    func testRecord_carriesNameHandleAndMaxWire() {
        let record = DiscoveryTXT.record(deviceName: "Robin's iPhone", recipientHandle: "age1example")
        XCTAssertEqual(record[DiscoveryTXT.nameKey], "Robin's iPhone")
        XCTAssertEqual(record[DiscoveryTXT.recipientKey], "age1example")
        // The advertised value is the version this build actually speaks — honest by construction.
        XCTAssertEqual(record[DiscoveryTXT.maxWireKey], String(WireProtocol.maxWireVersion))
    }

    func testMaxWire_parsesAndDefaults() {
        XCTAssertEqual(DiscoveryTXT.maxWire(from: [:]), 1)                    // v1.x peer: no key
        XCTAssertEqual(DiscoveryTXT.maxWire(from: ["mw": "1"]), 1)
        XCTAssertEqual(DiscoveryTXT.maxWire(from: ["mw": "2"]), 2)            // a v2 peer
        XCTAssertEqual(DiscoveryTXT.maxWire(from: ["mw": "abc"]), 1)          // garbage → 1
        XCTAssertEqual(DiscoveryTXT.maxWire(from: ["mw": "0"]), 1)            // nonsense → 1
        XCTAssertEqual(DiscoveryTXT.maxWire(from: ["mw": "-3"]), 1)
    }
}

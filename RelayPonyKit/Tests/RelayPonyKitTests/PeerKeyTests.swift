//
//  PeerKeyTests.swift
//  RelayPonyKitTests
//
//  Cross-platform parity vector for PeerKey. The same scalars, public keys, handles, and expected
//  K are asserted by the Android PeerKeyTests, so iOS (CryptoKit) and Android (BouncyCastle) are
//  proven byte-identical before any networking is built. The vector is deterministic: scalarA =
//  bytes 0x01..0x20, scalarB = bytes 0x20..0x01; the age1 handles are the real Bech32 encodings of
//  the derived public keys.
//

import XCTest
import CryptoKit
@testable import RelayPonyKit

final class PeerKeyTests: XCTestCase {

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

    private func raw(_ key: SymmetricKey) -> Data {
        key.withUnsafeBytes { Data($0) }
    }

    private let scalarA = "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"
    private let scalarB = "201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a090807060504030201"
    private let pubA = "07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c"
    private let pubB = "0d799600f6ffaee2e121e6b8f7a05dc66874b51db3102d0d71f799a09cb4c461"
    private let handleA = "age1q73he0q5yzfu3d64msd3p6rvksnrwjk3d2598mgtmlqt9wrdr37q2vrn72"
    private let handleB = "age1p4uevq8kl7hw9cfpu6u00gzace58fdgakvgz6rt377v6p895c3ss5ae3ad"
    private let expectedK = "f1d5349d5c3c8050a403b43b99dc75297e840c161920b6a62cd77ab19bbe3850"

    func testMatchesCrossPlatformVector() throws {
        let k = try PeerKey.derive(
            myScalar: hex(scalarA), peerPublic: hex(pubB),
            myHandle: handleA, peerHandle: handleB
        )
        XCTAssertEqual(raw(k), hex(expectedK))
    }

    func testSymmetricRegardlessOfInitiator() throws {
        let kFromA = try PeerKey.derive(
            myScalar: hex(scalarA), peerPublic: hex(pubB),
            myHandle: handleA, peerHandle: handleB
        )
        let kFromB = try PeerKey.derive(
            myScalar: hex(scalarB), peerPublic: hex(pubA),
            myHandle: handleB, peerHandle: handleA
        )
        XCTAssertEqual(raw(kFromA), raw(kFromB))
        XCTAssertEqual(raw(kFromB), hex(expectedK))
    }

    func testRejectsWrongScalarSize() {
        XCTAssertThrowsError(try PeerKey.derive(
            myScalar: Data(count: 31), peerPublic: hex(pubB),
            myHandle: handleA, peerHandle: handleB
        )) { error in
            XCTAssertEqual(error as? PeerKey.PeerKeyError, .badKeySize)
        }
    }
}

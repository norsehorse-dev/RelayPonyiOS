//
//  PqVectorsTests.swift
//  RelayPonyKitTests
//
//  Protocol v4 vectors (PROTOCOL_v4.md section 9). vectors/pq_vectors.json was produced by the 5.0
//  spike on Android and vectors/pq_from_swift.json by this core; both are fixed now, and this suite
//  and the Android PqVectorsTests assert the same two files through the library code.
//

import XCTest
import CryptoKit
import AgePonyCore
@testable import RelayPonyKit

final class PqVectorsTests: XCTestCase {

    private static let vectorsDir: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // RelayPonyKitTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // RelayPonyKit
        .deletingLastPathComponent()   // repo root
        .appendingPathComponent("vectors")

    private func load(_ name: String) throws -> [String: String] {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.vectorsDir.appendingPathComponent(name)))
        return try XCTUnwrap(object as? [String: String])
    }

    private func unhex(_ s: String) -> Data {
        var d = Data(capacity: s.count / 2)
        var idx = s.startIndex
        while idx < s.endIndex {
            let next = s.index(idx, offsetBy: 2)
            d.append(UInt8(s[idx..<next], radix: 16)!)
            idx = next
        }
        return d
    }

    private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    private func s(_ v: [String: String], _ key: String) throws -> String { try XCTUnwrap(v[key], "missing \(key)") }

    private func b64(_ v: [String: String], _ key: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: try s(v, key)), "bad base64 in \(key)")
    }

    private func hmac(_ key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    func testPublicKeysAndPqIds() throws {
        let v = try load("pq_vectors.json")
        let a = try PqIdentity(seed: unhex(try s(v, "seed_a")))
        let b = try PqIdentity(seed: unhex(try s(v, "seed_b")))
        XCTAssertEqual(hex(a.publicKey), try s(v, "pq_public_a"))
        XCTAssertEqual(hex(b.publicKey), try s(v, "pq_public_b"))
        XCTAssertEqual(a.publicKey.count, PqIdentity.publicKeyBytes)
        XCTAssertEqual(a.hybrid.publicKey, a.publicKey)
        XCTAssertEqual(PqPair.pqId(handle: try s(v, "handle_a"), pqPublicKey: a.publicKey), try s(v, "pq_id_a"))
        XCTAssertEqual(PqPair.pqId(handle: try s(v, "handle_b"), pqPublicKey: b.publicKey), try s(v, "pq_id_b"))
        // The id binds the key to the handle.
        XCTAssertNotEqual(PqPair.pqId(handle: try s(v, "handle_b"), pqPublicKey: a.publicKey), try s(v, "pq_id_a"))
    }

    func testSecretStringRoundTrips() throws {
        let v = try load("pq_vectors.json")
        let a = try PqIdentity(seed: unhex(try s(v, "seed_a")))
        XCTAssertTrue(a.secretString.hasPrefix("AGE-SECRET-KEY-PQ-1"))
        XCTAssertEqual(try PqIdentity(secretString: a.secretString).publicKey, a.publicKey)
        XCTAssertEqual(try PqIdentity(secretString: "  \(a.secretString)\n").publicKey, a.publicKey)
        XCTAssertThrowsError(try PqIdentity(secretString: "AGE-SECRET-KEY-1QYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQSZQGPQYQS3290GG"))
        XCTAssertThrowsError(try PqIdentity(secretString: ""))
        XCTAssertNotEqual(try PqIdentity.generate().publicKey, try PqIdentity.generate().publicKey)
    }

    func testIdentityStoreLifecycle() throws {
        let store = InMemoryIdentityStore()
        let first = try DeviceIdentity.loadOrCreatePq(store: store)
        XCTAssertTrue(try XCTUnwrap(try store.loadSecret()).hasPrefix("AGE-SECRET-KEY-PQ-1"))
        XCTAssertEqual(try DeviceIdentity.loadOrCreatePq(store: store).publicKey, first.publicKey)
        // A corrupt stored value is replaced, like the X25519 identity.
        let corrupt = InMemoryIdentityStore(secret: "nope")
        _ = try DeviceIdentity.loadOrCreatePq(store: corrupt)
        XCTAssertTrue(try XCTUnwrap(try corrupt.loadSecret()).hasPrefix("AGE-SECRET-KEY-PQ-1"))
    }

    func testKotlinCiphertextsDecapsulate() throws {
        let v = try load("pq_vectors.json")
        let a = try PqIdentity(seed: unhex(try s(v, "seed_a")))
        let b = try PqIdentity(seed: unhex(try s(v, "seed_b")))
        XCTAssertEqual(hex(try PqPair.decap(identity: b, ct: unhex(try s(v, "ct_a_to_b")))), try s(v, "ss_a_to_b"))
        XCTAssertEqual(hex(try PqPair.decap(identity: a, ct: unhex(try s(v, "ct_b_to_a")))), try s(v, "ss_b_to_a"))
        // And a fresh one made here.
        let out = try PqPair.encap(peerPqPublicKey: a.publicKey)
        XCTAssertEqual(out.ct.count, PqPair.ctBytes)
        XCTAssertEqual(try PqPair.decap(identity: a, ct: out.ct), out.sharedSecret)
        XCTAssertThrowsError(try PqPair.encap(peerPqPublicKey: Data(count: 32)))
        XCTAssertThrowsError(try PqPair.encap(peerPqPublicKey: Data(repeating: 0xff, count: 1216)))
        XCTAssertThrowsError(try PqPair.decap(identity: a, ct: Data(count: 10)))
    }

    func testPairSecretIsTheSameFromEitherSide() throws {
        let v = try load("pq_vectors.json")
        let hA = try s(v, "handle_a"), hB = try s(v, "handle_b")
        let idA = try s(v, "pq_id_a"), idB = try s(v, "pq_id_b")
        let ssA = unhex(try s(v, "ss_a_to_b")), ssB = unhex(try s(v, "ss_b_to_a"))
        let asA = try PqPair.pairSecret(handleA: hA, pqIdA: idA, ssFromA: ssA, handleB: hB, pqIdB: idB, ssFromB: ssB)
        let asB = try PqPair.pairSecret(handleA: hB, pqIdA: idB, ssFromA: ssB, handleB: hA, pqIdB: idA, ssFromB: ssA)
        XCTAssertEqual(hex(asA), try s(v, "pair_secret"))
        XCTAssertEqual(hex(asB), try s(v, "pair_secret"))
        let swapped = try PqPair.pairSecret(handleA: hA, pqIdA: idA, ssFromA: ssB, handleB: hB, pqIdB: idB, ssFromB: ssA)
        XCTAssertNotEqual(hex(swapped), try s(v, "pair_secret"))
        XCTAssertThrowsError(try PqPair.pairSecret(handleA: hA, pqIdA: idA, ssFromA: ssA, handleB: hA, pqIdB: idA, ssFromB: ssB))
    }

    func testK5MatchesForEveryPurposeFromEitherSide() throws {
        let v = try load("pq_vectors.json")
        let hA = try s(v, "handle_a"), hB = try s(v, "handle_b")
        let scalarA = unhex(try s(v, "scalar_a")), scalarB = unhex(try s(v, "scalar_b"))
        let secret = unhex(try s(v, "pair_secret"))
        let infos = ["k5_hello": PqPair.helloInfo, "k5_signal": PqPair.signalMacInfo,
                     "k5_peerkey": PqPair.peerKeyInfo, "k5_confirm": PqPair.confirmInfo]
        for (name, info) in infos {
            XCTAssertEqual(hex(try PqPair.k5(myScalar: scalarA, myHandle: hA, peerHandle: hB, pairSecret: secret, info: info)), try s(v, name), name)
            XCTAssertEqual(hex(try PqPair.k5(myScalar: scalarB, myHandle: hB, peerHandle: hA, pairSecret: secret, info: info)), try s(v, name), name)
        }
        XCTAssertThrowsError(try PqPair.k5(myScalar: scalarA, myHandle: hA, peerHandle: "age1pq1notahandle", pairSecret: secret, info: PqPair.helloInfo))

        // The tags built on it.
        let timeMs = try XCTUnwrap(UInt64(try s(v, "hello_time_ms")))
        var tagged = Data("RPH2".utf8)
        withUnsafeBytes(of: timeMs.bigEndian) { tagged.append(contentsOf: $0) }
        tagged.append(unhex(try s(v, "hello_body")))
        XCTAssertEqual(hex(hmac(unhex(try s(v, "k5_hello")), tagged)), try s(v, "rph2_tag"))
        XCTAssertEqual(hex(hmac(unhex(try s(v, "k5_confirm")), Data("\(hA)|\(hB)".utf8))), try s(v, "confirm_a_to_b"))
    }

    func testSealedFixturesOpen() throws {
        let v = try load("pq_vectors.json")
        let b = try PqIdentity(seed: unhex(try s(v, "seed_b")))
        XCTAssertEqual(try Age.decrypt(ciphertext: try b64(v, "rpg1_sealed_to_b"), identities: [b.hybrid]), try b64(v, "rpg1_plain"))
        XCTAssertEqual(try Age.decrypt(ciphertext: try b64(v, "rps3_sealed_to_b"), identities: [b.hybrid]), try b64(v, "rps3_plain"))
        // And through the pairing path, with both of a device's identities offered.
        let x = X25519Identity.generate()
        let plain = try PairMessages.open(try b64(v, "rpg1_sealed_to_b"), identities: [x, b.hybrid])
        XCTAssertEqual(Data(plain.utf8), try b64(v, "rpg1_plain"))
    }

    func testSwiftFixtureStillOpens() throws {
        let v = try load("pq_vectors.json")
        let w = try load("pq_from_swift.json")
        let a = try PqIdentity(seed: unhex(try s(v, "seed_a")))
        XCTAssertEqual(try s(w, "pq_public_a"), hex(a.publicKey))
        XCTAssertEqual(hex(try PqPair.decap(identity: a, ct: unhex(try s(w, "swift_ct_to_a")))), try s(w, "swift_ss_to_a"))
        XCTAssertEqual(try Age.decrypt(ciphertext: try b64(w, "swift_sealed_to_a"), identities: [a.hybrid]), try b64(w, "swift_plain"))
    }
}

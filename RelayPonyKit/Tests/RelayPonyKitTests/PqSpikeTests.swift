//
//  PqSpikeTests.swift
//  RelayPonyKitTests
//
//  5.0 spike (plan section 5). Proves, before any app code, that the Swift and Kotlin age cores
//  agree byte for byte on the raw hybrid KEM and on everything protocol v4 derives from it.
//
//  Reads vectors/pq_vectors.json, written by the Android PqSpikeTests, and reproduces every value
//  in it from the fixed inputs. Then writes vectors/pq_from_swift.json for the Android test to
//  open. Both tests are skipped until pq_vectors.json has been copied in.
//
//  The derivations here are the draft of protocol v4. They move into RelayPonyKit in C5.
//

import XCTest
import CryptoKit
import AgePonyCore
@testable import RelayPonyKit

final class PqSpikeTests: XCTestCase {

    // MARK: - Files

    private static let vectorsDir: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // RelayPonyKitTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // RelayPonyKit
        .deletingLastPathComponent()   // repo root
        .appendingPathComponent("vectors")

    private func loadVectors() throws -> [String: String] {
        let url = Self.vectorsDir.appendingPathComponent("pq_vectors.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path),
                          "vectors/pq_vectors.json not there yet: run the Android spike and copy it over")
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        return try XCTUnwrap(object as? [String: String])
    }

    // MARK: - Helpers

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

    private func value(_ v: [String: String], _ key: String) throws -> String {
        try XCTUnwrap(v[key], "missing \(key)")
    }

    private func b64(_ v: [String: String], _ key: String) throws -> Data {
        try XCTUnwrap(Data(base64Encoded: try value(v, key)), "bad base64 in \(key)")
    }

    private func hkdf(_ ikm: Data, salt: Data, info: String) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(info.utf8), outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    private func hmac(_ key: Data, _ message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
    }

    // MARK: - Protocol v4 draft derivations

    /// pqId = b64u(SHA-256("relaypony/pqid/v1" || 0x00 || handle || 0x00 || pqPublicKey))
    private func pqId(handle: String, pqPublic: Data) -> String {
        var input = Data("relaypony/pqid/v1".utf8)
        input.append(0)
        input.append(contentsOf: handle.utf8)
        input.append(0)
        input.append(pqPublic)
        return B64u.encode(Data(SHA256.hash(data: input)))
    }

    /// pairSecret = HKDF(ss(lo to hi) || ss(hi to lo),
    ///                   salt = lo || 0x00 || hi || 0x00 || pqIdLo || pqIdHi, "relaypony/pair/pq/v1")
    private func pairSecret(lo: String, hi: String, pqIdLo: String, pqIdHi: String,
                            ssLoToHi: Data, ssHiToLo: Data) -> Data {
        var salt = Data(lo.utf8)
        salt.append(0)
        salt.append(contentsOf: hi.utf8)
        salt.append(0)
        salt.append(contentsOf: pqIdLo.utf8)
        salt.append(contentsOf: pqIdHi.utf8)
        return hkdf(ssLoToHi + ssHiToLo, salt: salt, info: "relaypony/pair/pq/v1")
    }

    /// K5(info) = HKDF(X25519(mine, theirs) || pairSecret, salt = lo || 0x00 || hi, info)
    private func k5(myScalar: Data, peerPublic: Data, myHandle: String, peerHandle: String,
                    pairSecret: Data, info: String) throws -> Data {
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: myScalar)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let dh = try priv.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Data($0) }
        var salt = Data(min(myHandle, peerHandle).utf8)
        salt.append(0)
        salt.append(contentsOf: max(myHandle, peerHandle).utf8)
        return hkdf(dh + pairSecret, salt: salt, info: info)
    }

    private func timed<T>(_ label: String, runs: Int = 20, _ block: () throws -> T) rethrows -> T {
        var last = try block()                               // warm-up, not counted
        let start = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<runs { last = try block() }
        let perRunMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 / Double(runs)
        print(label.padding(toLength: 28, withPad: " ", startingAt: 0) + String(format: "%8.3f ms", perRunMs))
        return last
    }

    // MARK: - Tests

    func testReproducesKotlinVectors() throws {
        let v = try loadVectors()
        print("RelayPony 5.0 spike, Swift side")

        let handleA = try value(v, "handle_a")
        let handleB = try value(v, "handle_b")
        let scalarA = unhex(try value(v, "scalar_a"))
        let scalarB = unhex(try value(v, "scalar_b"))
        // Raw X25519 public keys behind the two handles (the PeerKey vector).
        let pubA = unhex("07a37cbc142093c8b755dc1b10e86cb426374ad16aa853ed0bdfc0b2b86d1c7c")
        let pubB = unhex("0d799600f6ffaee2e121e6b8f7a05dc66874b51db3102d0d71f799a09cb4c461")
        let seedA = unhex(try value(v, "seed_a"))
        let seedB = unhex(try value(v, "seed_b"))

        // Same seeds, same hybrid public keys, through both key types.
        let privA = try timed("key from seed") { try HpkeMlkem768X25519.PrivateKey(seed: seedA) }
        let privB = try HpkeMlkem768X25519.PrivateKey(seed: seedB)
        XCTAssertEqual(hex(privA.publicKey), try value(v, "pq_public_a"))
        XCTAssertEqual(hex(privB.publicKey), try value(v, "pq_public_b"))
        XCTAssertEqual(try HybridIdentity(seed: seedA).publicKey, privA.publicKey)
        XCTAssertEqual(try HybridIdentity(seed: seedB).publicKey, privB.publicKey)

        let pqIdA = pqId(handle: handleA, pqPublic: privA.publicKey)
        let pqIdB = pqId(handle: handleB, pqPublic: privB.publicKey)
        XCTAssertEqual(pqIdA, try value(v, "pq_id_a"))
        XCTAssertEqual(pqIdB, try value(v, "pq_id_b"))

        // The Kotlin ciphertexts decapsulate to the Kotlin secrets.
        let ctAtoB = unhex(try value(v, "ct_a_to_b"))
        let ctBtoA = unhex(try value(v, "ct_b_to_a"))
        let ssAtoB = try timed("decap") { try HpkeMlkem768X25519.decap(priv: privB, enc: ctAtoB) }
        let ssBtoA = try HpkeMlkem768X25519.decap(priv: privA, enc: ctBtoA)
        XCTAssertEqual(hex(ssAtoB), try value(v, "ss_a_to_b"))
        XCTAssertEqual(hex(ssBtoA), try value(v, "ss_b_to_a"))
        _ = try timed("encap") { try HpkeMlkem768X25519.encap(publicKey: privB.publicKey) }

        let lo = min(handleA, handleB)
        let hi = max(handleA, handleB)
        XCTAssertEqual(lo, handleB)                          // so lo to hi is B to A
        let secret = pairSecret(lo: lo, hi: hi, pqIdLo: pqIdB, pqIdHi: pqIdA, ssLoToHi: ssBtoA, ssHiToLo: ssAtoB)
        XCTAssertEqual(hex(secret), try value(v, "pair_secret"))

        let infos = [
            "k5_hello": "relaypony/hello/v2",
            "k5_signal": "relaypony/signal/mac/v2",
            "k5_peerkey": "relaypony/ponydirect/peerkey/v2",
            "k5_confirm": "relaypony/pq/confirm/v1",
        ]
        var keys: [String: Data] = [:]
        for (name, info) in infos {
            let fromA = try k5(myScalar: scalarA, peerPublic: pubB, myHandle: handleA, peerHandle: handleB,
                               pairSecret: secret, info: info)
            let fromB = try k5(myScalar: scalarB, peerPublic: pubA, myHandle: handleB, peerHandle: handleA,
                               pairSecret: secret, info: info)
            XCTAssertEqual(fromA, fromB, name)
            XCTAssertEqual(hex(fromA), try value(v, name), name)
            keys[name] = fromA
        }

        // RPH2 tag and the confirm tag.
        let helloBody = unhex(try value(v, "hello_body"))
        let timeMs = try XCTUnwrap(UInt64(try value(v, "hello_time_ms")))
        var tagged = Data("RPH2".utf8)
        withUnsafeBytes(of: timeMs.bigEndian) { tagged.append(contentsOf: $0) }
        tagged.append(helloBody)
        XCTAssertEqual(hex(hmac(try XCTUnwrap(keys["k5_hello"]), tagged)), try value(v, "rph2_tag"))
        XCTAssertEqual(hex(hmac(try XCTUnwrap(keys["k5_confirm"]), Data("\(handleA)|\(handleB)".utf8))),
                       try value(v, "confirm_a_to_b"))

        // The Kotlin-sealed age files open with B's hybrid identity.
        let identityB = try HybridIdentity(seed: seedB)
        let sealedRpg1 = try b64(v, "rpg1_sealed_to_b")
        let rpg1 = try timed("age open, RPG1") { try Age.decrypt(ciphertext: sealedRpg1, identities: [identityB]) }
        XCTAssertEqual(rpg1, try b64(v, "rpg1_plain"))
        XCTAssertEqual(try Age.decrypt(ciphertext: try b64(v, "rps3_sealed_to_b"), identities: [identityB]),
                       try b64(v, "rps3_plain"))
    }

    func testWritesOutputForKotlin() throws {
        let v = try loadVectors()
        let seedA = unhex(try value(v, "seed_a"))
        let seedB = unhex(try value(v, "seed_b"))
        let privA = try HpkeMlkem768X25519.PrivateKey(seed: seedA)
        let privB = try HpkeMlkem768X25519.PrivateKey(seed: seedB)

        // A fresh encapsulation to A, and an age file sealed to A, for the Kotlin side to open.
        let (ss, ct) = try HpkeMlkem768X25519.encap(publicKey: privA.publicKey)
        XCTAssertEqual(try HpkeMlkem768X25519.decap(priv: privA, enc: ct), ss)
        let plain = try b64(v, "rpg1_plain")
        let recipientA = try HybridRecipient(publicKey: privA.publicKey)
        let identityA = try HybridIdentity(seed: seedA)
        let sealed = try timed("age seal, RPG1") { try Age.encrypt(plaintext: plain, to: [recipientA]) }
        XCTAssertEqual(try Age.decrypt(ciphertext: sealed, identities: [identityA]), plain)
        print("RPG1 sealed (Swift)".padding(toLength: 28, withPad: " ", startingAt: 0) + "\(sealed.count) bytes")

        let out: [String: String] = [
            "pq_public_a": hex(privA.publicKey),
            "pq_public_b": hex(privB.publicKey),
            "swift_ct_to_a": hex(ct),
            "swift_ss_to_a": hex(ss),
            "swift_plain": plain.base64EncodedString(),
            "swift_sealed_to_a": sealed.base64EncodedString(),
        ]
        let data = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: Self.vectorsDir.appendingPathComponent("pq_from_swift.json"))
    }
}

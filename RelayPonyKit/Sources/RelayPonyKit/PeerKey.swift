//
//  PeerKey.swift
//  RelayPonyKit
//
//  Derives the stable 32-byte symmetric key PonyDirect needs per peer, from material RelayPony
//  already holds: this device's age X25519 secret and the peer's age X25519 public key (its pinned
//  age1... handle). The key is used only for PonyDirect's handshake and datagram MACs; it is never
//  an age key and is never stored.
//
//      K = HKDF-SHA256(
//            ikm  = X25519(myScalar, peerPublic),
//            salt = sorted(myHandle, peerHandle)[0] || 0x00 || sorted(...)[1],
//            info = "relaypony/ponydirect/peerkey/v1",
//            len  = 32)
//
//  The handles are sorted before salting so both devices compute the same K regardless of which
//  side initiates, the same construction Sas already uses. This is CryptoKit-only (no AgePonyCore
//  dependency); getting the raw scalar and the peer's raw public out of the age identity / handle
//  is the caller's job, done once in the PonyDirect key provider. Byte-parity with the Android
//  (BouncyCastle) implementation is fixed by the shared vector in PeerKeyTests.
//

import CryptoKit
import Foundation

public enum PeerKey {

    public enum PeerKeyError: Error, Equatable {
        case badKeySize
        case zeroSharedSecret
    }

    private static let info = Data("relaypony/ponydirect/peerkey/v1".utf8)

    /// HKDF info for the signaling-blob MAC key (4.0 sealed signaling). Same X25519 input and salt
    /// as the PonyDirect key, different info, so the two keys are independent. Same as Android.
    public static let signalMacInfo = Data("relaypony/signal/mac/v1".utf8)

    /// Derive from raw 32-byte X25519 material. `myHandle` / `peerHandle` salt the KDF only.
    public static func derive(
        myScalar: Data,
        peerPublic: Data,
        myHandle: String,
        peerHandle: String
    ) throws -> SymmetricKey {
        try derive(myScalar: myScalar, peerPublic: peerPublic, myHandle: myHandle,
                   peerHandle: peerHandle, info: info)
    }

    /// As `derive`, with an explicit HKDF `info` for a purpose-separated key.
    public static func derive(
        myScalar: Data,
        peerPublic: Data,
        myHandle: String,
        peerHandle: String,
        info: Data
    ) throws -> SymmetricKey {
        guard myScalar.count == 32, peerPublic.count == 32 else { throw PeerKeyError.badKeySize }

        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: myScalar)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let shared = try priv.sharedSecretFromKeyAgreement(with: pub)

        // Reject a zero shared secret (low-order point), matching age's own guard.
        let allZero = shared.withUnsafeBytes { raw in raw.allSatisfy { $0 == 0 } }
        if allZero { throw PeerKeyError.zeroSharedSecret }

        let lo = min(myHandle, peerHandle)
        let hi = max(myHandle, peerHandle)
        var salt = Data(lo.utf8)
        salt.append(0)
        salt.append(contentsOf: hi.utf8)

        return shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: salt,
            sharedInfo: info,
            outputByteCount: 32
        )
    }
}

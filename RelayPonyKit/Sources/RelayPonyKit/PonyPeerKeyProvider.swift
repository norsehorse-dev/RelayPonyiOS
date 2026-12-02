//
//  PonyPeerKeyProvider.swift
//  RelayPonyKit
//
//  Feeds PonyDirect the per-peer key derived from RelayPony's own pairing material: this device's age
//  X25519 secret and the peer's pinned age1 handle (the peerID PonyDirect passes here). No new secret
//  and no re-pairing; the derivation and its cross-platform vector live in PeerKey.
//

import Foundation
import AgePonyCore
import PonyDirect

public final class PonyPeerKeyProvider: PonyDirectKeyProvider {

    private let myScalar: Data
    private let myHandle: String
    private let pq: PqLink

    /// - myScalar: this device's 32-byte age X25519 secret (X25519Identity.privateKey)
    /// - myHandle: this device's age1 recipient handle
    /// - pq: 5.0, each paired device's post-quantum state. Once a pair holds its secret the key is
    ///   K5("relaypony/ponydirect/peerkey/v2") instead (PROTOCOL_v4.md section 6). Both devices
    ///   hold the secret before either one will start a transfer, so they always pick the same key.
    public init(myScalar: Data, myHandle: String, pq: PqLink = .none) {
        self.myScalar = myScalar
        self.myHandle = myHandle
        self.pq = pq
    }

    public func pairKey(forPeer peerID: String) -> Data? {
        if let k5 = pq.k5(peerID, info: PqPair.peerKeyInfo) { return k5 }
        // peerID is the peer's age1 handle; decode it to its raw X25519 public key.
        guard let peerPublic = try? X25519Recipient(ageRecipient: peerID).publicKey else { return nil }
        guard let key = try? PeerKey.derive(myScalar: myScalar, peerPublic: peerPublic,
                                            myHandle: myHandle, peerHandle: peerID) else { return nil }
        return key.withUnsafeBytes { Data($0) }
    }
}

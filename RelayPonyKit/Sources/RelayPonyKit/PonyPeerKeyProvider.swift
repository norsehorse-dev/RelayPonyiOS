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

    /// - myScalar: this device's 32-byte age X25519 secret (X25519Identity.privateKey)
    /// - myHandle: this device's age1 recipient handle
    public init(myScalar: Data, myHandle: String) {
        self.myScalar = myScalar
        self.myHandle = myHandle
    }

    public func pairKey(forPeer peerID: String) -> Data? {
        // peerID is the peer's age1 handle; decode it to its raw X25519 public key.
        guard let peerPublic = try? X25519Recipient(ageRecipient: peerID).publicKey else { return nil }
        guard let key = try? PeerKey.derive(myScalar: myScalar, peerPublic: peerPublic,
                                            myHandle: myHandle, peerHandle: peerID) else { return nil }
        return key.withUnsafeBytes { Data($0) }
    }
}

//
//  SealedSignal.swift
//  RelayPonyKit
//
//  Sealed signaling (4.0 P0, relay finding R1), the iOS twin of the Android SealedSignal. Every WAN
//  signaling blob between paired devices is age-encrypted to the recipient's handle, so the relay
//  and anyone polling see only an age file, never the ICE candidates (IP addresses) inside.
//
//  age is anonymous, so the plaintext also carries a MAC proving the sender holds the age secret
//  behind its claimed `from` handle:
//
//    K_sig  = HKDF-SHA256(X25519(mySecret, peerPublic), salt = sorted handles joined by 0x00,
//                         info = "relaypony/signal/mac/v1", 32)
//    inner  = "RPS2|<kind>|<from>|<to>|<sessionNonceHex>|<candidates>"
//    tag    = HMAC-SHA256(K_sig, UTF-8(inner))
//    plain  = inner + "|" + hex(tag)
//    sealed = age_encrypt(to: <to>, UTF-8(plain))   (binary age file, carried base64 by the relay)
//
//  Byte parity with Android is pinned by the vector in SealedSignalTests.
//

import Foundation
import CryptoKit
import AgePonyCore

public enum SealedSignal {

    public static let prefix = "RPS2"

    /// 5.0 (PROTOCOL_v4.md section 6): the same line with prefix `RPS3`, its tag under
    /// K5("relaypony/signal/mac/v2") and the age file sealed to the peer's hybrid key. Used with a
    /// peer once the pair holds its post-quantum secret; `RPS2` from such a peer is a downgrade.
    public static let prefixV3 = "RPS3"

    /// Every age v1 file starts with these bytes; how a sealed relay payload is recognised.
    public static let ageMagic = Data("age-encryption.org/v1".utf8)

    /// Largest sealed blob accepted before decrypting. Real ones are well under 2 KiB.
    public static let maxSealedBytes = 16 * 1024

    public enum SealError: Error, Equatable {
        case malformed(String)
        case notAddressedHere
        case badTag
        case tooLarge
        /// 5.0: a v3-form line from a post-quantum pair, or a v4-form line with no pair secret.
        case downgrade
    }

    public static func isSealed(_ data: Data) -> Bool {
        data.count >= ageMagic.count && data.prefix(ageMagic.count) == ageMagic
    }

    /// The text the MAC covers. Exposed for the cross-platform vector test.
    public static func inner(_ b: SignalBlob, prefix: String = SealedSignal.prefix) -> String {
        let nonceHex = b.sessionNonce.map { SignalBlob.hex($0) } ?? ""
        return [prefix, b.kind.rawValue, b.from, b.to, nonceHex, b.candidates.joined(separator: ",")]
            .joined(separator: "|")
    }

    /// 5.0: seal `blob` the way the pair's state calls for. With a pair secret and the peer's hybrid
    /// key it is an `RPS3` to the hybrid key; otherwise the 4.x `RPS2` to the handle.
    public static func seal(_ blob: SignalBlob, myScalar: Data, myHandle: String, pq: PqLink) throws -> Data {
        guard let k5 = pq.k5(blob.to, info: PqPair.signalMacInfo), let peerPq = pq.peerPq(blob.to) else {
            return try seal(blob, myScalar: myScalar, myHandle: myHandle)
        }
        guard blob.from == myHandle else { throw SealError.malformed("can only seal blobs from this device") }
        let text = inner(blob, prefix: prefixV3)
        let plain = text + "|" + SignalBlob.hex(tag(key: SymmetricKey(data: k5), inner: text))
        return try Age.encrypt(plaintext: Data(plain.utf8), to: [try PqPair.recipient(pqPublicKey: peerPq)])
    }

    /// 5.0: authenticate an already-decrypted signaling line of either generation. An `RPS3` needs
    /// the pair's K5. An `RPS2` is only taken from a peer that has never sent a hybrid key, and not
    /// at all when the user requires post-quantum: from anyone else it is a downgrade.
    public static func parse(_ plain: String, myScalar: Data, myHandle: String, pq: PqLink) throws -> SignalBlob {
        guard plain.hasPrefix(prefixV3 + "|") else {
            let blob = try parse(plain, myScalar: myScalar, myHandle: myHandle)
            if pq.requirePq || pq.mode(blob.from) != .classic { throw SealError.downgrade }
            return blob
        }
        guard let cut = plain.range(of: "|", options: .backwards) else { throw SealError.malformed("not text") }
        let text = String(plain[..<cut.lowerBound])
        let tagHex = String(plain[cut.upperBound...])
        let parts = text.components(separatedBy: "|")
        guard parts.count == 6 else { throw SealError.malformed("fields") }
        guard let kind = SignalBlob.Kind(rawValue: parts[1]) else { throw SealError.malformed("kind") }
        let from = parts[2], to = parts[3]
        guard !from.isEmpty, to == myHandle else { throw SealError.notAddressedHere }
        guard tagHex.count == 64, let got = try? SignalBlob.unhex(tagHex) else { throw SealError.badTag }
        guard let k5 = pq.k5(from, info: PqPair.signalMacInfo) else { throw SealError.downgrade }
        guard HMAC<SHA256>.isValidAuthenticationCode(got, authenticating: Data(text.utf8), using: SymmetricKey(data: k5)) else {
            throw SealError.badTag
        }
        let nonce = parts[4].isEmpty ? nil : try SignalBlob.unhex(parts[4])
        let candidates = parts[5].isEmpty ? [] : parts[5].components(separatedBy: ",")
        return SignalBlob(kind: kind, from: from, to: to, sessionNonce: nonce, candidates: candidates)
    }

    public static func macKey(myScalar: Data, myHandle: String, peerHandle: String) throws -> SymmetricKey {
        let peerPublic = try X25519Recipient(ageRecipient: peerHandle).publicKey
        return try PeerKey.derive(myScalar: myScalar, peerPublic: peerPublic, myHandle: myHandle,
                                  peerHandle: peerHandle, info: PeerKey.signalMacInfo)
    }

    public static func tag(key: SymmetricKey, inner: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(inner.utf8), using: key))
    }

    /// Seal `blob` (whose `from` must be `myHandle`) to its `to` handle.
    public static func seal(_ blob: SignalBlob, myScalar: Data, myHandle: String) throws -> Data {
        guard blob.from == myHandle else { throw SealError.malformed("can only seal blobs from this device") }
        let key = try macKey(myScalar: myScalar, myHandle: myHandle, peerHandle: blob.to)
        let text = inner(blob)
        let plain = text + "|" + SignalBlob.hex(tag(key: key, inner: text))
        let recipient = try X25519Recipient(ageRecipient: blob.to)
        return try Age.encrypt(plaintext: Data(plain.utf8), to: [recipient])
    }

    /// Decrypt and authenticate a sealed blob addressed to `myHandle`. Throws on anything wrong:
    /// not for us, malformed, or a bad tag. A blob that opens has a `from` proven by the tag.
    public static func open(_ sealed: Data, identity: any AgeIdentity, myScalar: Data, myHandle: String) throws -> SignalBlob {
        if sealed.count > maxSealedBytes { throw SealError.tooLarge }
        let plainData = try Age.decrypt(ciphertext: sealed, identities: [identity])
        guard let plain = String(data: plainData, encoding: .utf8) else { throw SealError.malformed("not text") }
        return try parse(plain, myScalar: myScalar, myHandle: myHandle)
    }

    /// Authenticate an already-decrypted `RPS2` line (for callers that opened the age file
    /// themselves to dispatch on its prefix, PROTOCOL_v3.md section 6.1).
    public static func parse(_ plain: String, myScalar: Data, myHandle: String) throws -> SignalBlob {
        guard let cut = plain.range(of: "|", options: .backwards) else { throw SealError.malformed("not text") }
        let text = String(plain[..<cut.lowerBound])
        let tagHex = String(plain[cut.upperBound...])
        let parts = text.components(separatedBy: "|")
        guard parts.count == 6, parts[0] == prefix else { throw SealError.malformed("fields") }
        guard let kind = SignalBlob.Kind(rawValue: parts[1]) else { throw SealError.malformed("kind") }
        let from = parts[2], to = parts[3]
        guard !from.isEmpty, to == myHandle else { throw SealError.notAddressedHere }
        guard tagHex.count == 64, let got = try? SignalBlob.unhex(tagHex) else { throw SealError.badTag }
        guard let key = try? macKey(myScalar: myScalar, myHandle: myHandle, peerHandle: from) else {
            throw SealError.malformed("sender handle")
        }
        guard HMAC<SHA256>.isValidAuthenticationCode(got, authenticating: Data(text.utf8), using: key) else {
            throw SealError.badTag
        }
        let nonce = parts[4].isEmpty ? nil : try SignalBlob.unhex(parts[4])
        let candidates = parts[5].isEmpty ? [] : parts[5].components(separatedBy: ",")
        return SignalBlob(kind: kind, from: from, to: to, sessionNonce: nonce, candidates: candidates)
    }
}

/// Peers seen sending sealed (4.0) WAN signaling. They get sealed blobs only, and plaintext blobs
/// claiming to be from them are dropped as a downgrade. Kept apart from the trust store so the
/// pinned model and its backups don't change.
public final class SealedPeerStore: @unchecked Sendable {
    public static let shared = SealedPeerStore()

    private let defaults: UserDefaults
    private let key = "relaypony.sealedPeers"
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func contains(_ handle: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (defaults.stringArray(forKey: key) ?? []).contains(handle)
    }

    public func mark(_ handle: String) {
        lock.lock(); defer { lock.unlock() }
        var set = defaults.stringArray(forKey: key) ?? []
        if !set.contains(handle) { set.append(handle); defaults.set(set, forKey: key) }
    }
}

//
//  PostQuantum.swift
//  RelayPonyKit
//
//  5.0, protocol v4: this device's post-quantum key, the key derivations built on it, and the key
//  exchange between paired devices (PROTOCOL_v4.md sections 2 to 4). The iOS twin of the Android
//  PqKey.kt and PqExchange.kt; byte parity is fixed by vectors/pq_vectors.json, which both
//  platforms' tests assert.
//

import CryptoKit
import Foundation
import AgePonyCore

// MARK: - Identity

/// This device's post-quantum identity: an age hybrid MLKEM768-X25519 key, `AGE-SECRET-KEY-PQ-1...`,
/// built from a 32-byte random seed.
///
/// It sits beside the X25519 identity and never replaces it. The `age1` handle stays the device's
/// address; this key is what sealed messages (and, from C6, files) are encrypted to once a pair has
/// exchanged hybrid keys. The seed is independent of the X25519 secret on purpose: that secret is
/// what a quantum computer recovers from the public handle.
public struct PqIdentity {
    /// The age identity, for opening files sealed to the hybrid key.
    public let hybrid: HybridIdentity
    /// The raw KEM key behind the same seed, for `PqPair.decap`.
    let kemKey: HpkeMlkem768X25519.PrivateKey

    public static let publicKeyBytes = 1216

    /// The 1216-byte hybrid public key.
    public var publicKey: Data { kemKey.publicKey }

    /// The `AGE-SECRET-KEY-PQ-1...` string, for the Keychain and backups.
    public var secretString: String { hybrid.ageIdentityString }

    public init(seed: Data) throws {
        hybrid = try HybridIdentity(seed: seed)
        kemKey = try HpkeMlkem768X25519.PrivateKey(seed: seed)
    }

    /// Parse an `AGE-SECRET-KEY-PQ-1...` string.
    public init(secretString: String) throws {
        let parsed = try HybridIdentity(ageIdentity: secretString.trimmingCharacters(in: .whitespacesAndNewlines))
        try self.init(seed: parsed.seed)
    }

    public static func generate() throws -> PqIdentity {
        try PqIdentity(seed: try HybridIdentity.generate().seed)
    }
}

public extension DeviceIdentity {
    /// Return the stored post-quantum identity, or generate, persist, and return one. Kept in its
    /// own Keychain item, so the X25519 identity is read and written exactly as before.
    static func loadOrCreatePq(store: IdentityStore) throws -> PqIdentity {
        if let secret = try store.loadSecret(), let existing = try? PqIdentity(secretString: secret) {
            return existing
        }
        let fresh = try PqIdentity.generate()
        try store.saveSecret(fresh.secretString)
        return fresh
    }
}

// MARK: - Derivations

/// Protocol v4 key derivations (PROTOCOL_v4.md sections 2 and 3).
public enum PqPair {
    public static let pqIdLabel = "relaypony/pqid/v1"
    public static let pairSecretInfo = "relaypony/pair/pq/v1"

    public static let helloInfo = "relaypony/hello/v2"
    public static let signalMacInfo = "relaypony/signal/mac/v2"
    public static let peerKeyInfo = "relaypony/ponydirect/peerkey/v2"
    public static let confirmInfo = "relaypony/pq/confirm/v1"

    /// v3-family info for the key message tag (section 4): `K("relaypony/pq/key/v1")`, X25519 only.
    public static let keyMessageInfo = Data("relaypony/pq/key/v1".utf8)

    /// Size of one encapsulation to a hybrid key.
    public static let ctBytes = 1120

    public enum PqError: Error, Equatable {
        case badPublicKey
        case badEncapsulation
        case badHandle
        case samePeer
    }

    /// pqId = b64u(SHA-256("relaypony/pqid/v1" || 0x00 || handle || 0x00 || pqPublicKey)), 43 characters.
    public static func pqId(handle: String, pqPublicKey: Data) -> String {
        var input = Data(pqIdLabel.utf8)
        input.append(0)
        input.append(contentsOf: handle.utf8)
        input.append(0)
        input.append(pqPublicKey)
        return B64u.encode(Data(SHA256.hash(data: input)))
    }

    private static func hkdf(_ ikm: Data, salt: Data, info: String) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(info.utf8), outputByteCount: 32)
        return key.withUnsafeBytes { Data($0) }
    }

    /// pairSecret = HKDF(ss(lo to hi) || ss(hi to lo),
    ///                   salt = lo || 0x00 || hi || 0x00 || pqIdLo || pqIdHi, "relaypony/pair/pq/v1")
    ///
    /// `lo` / `hi` are the two age1 handles sorted as strings. Each `ss` argument is named for the
    /// device that encapsulated it.
    public static func pairSecret(handleA: String, pqIdA: String, ssFromA: Data,
                                  handleB: String, pqIdB: String, ssFromB: Data) throws -> Data {
        guard handleA != handleB else { throw PqError.samePeer }
        guard ssFromA.count == 32, ssFromB.count == 32 else { throw PqError.badEncapsulation }
        let aIsLo = handleA < handleB
        var salt = Data((aIsLo ? handleA : handleB).utf8)
        salt.append(0)
        salt.append(contentsOf: (aIsLo ? handleB : handleA).utf8)
        salt.append(0)
        salt.append(contentsOf: (aIsLo ? pqIdA : pqIdB).utf8)
        salt.append(contentsOf: (aIsLo ? pqIdB : pqIdA).utf8)
        let ikm = aIsLo ? ssFromA + ssFromB : ssFromB + ssFromA
        return hkdf(ikm, salt: salt, info: pairSecretInfo)
    }

    /// The v2 pair key family. Hybrid: it holds if either X25519 or ML-KEM holds.
    ///
    ///   K5(info) = HKDF(X25519(mySecret, peerPublic) || pairSecret, salt = lo || 0x00 || hi, info)
    public static func k5(myScalar: Data, myHandle: String, peerHandle: String, pairSecret: Data, info: String) throws -> Data {
        guard myScalar.count == 32, pairSecret.count == 32 else { throw PqError.badEncapsulation }
        guard let peerPublic = try? X25519Recipient(ageRecipient: peerHandle).publicKey else { throw PqError.badHandle }
        let priv = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: myScalar)
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublic)
        let dh = try priv.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Data($0) }
        guard dh.contains(where: { $0 != 0 }) else { throw PeerKey.PeerKeyError.zeroSharedSecret }
        var salt = Data(min(myHandle, peerHandle).utf8)
        salt.append(0)
        salt.append(contentsOf: max(myHandle, peerHandle).utf8)
        return hkdf(dh + pairSecret, salt: salt, info: info)
    }

    /// Encapsulate to a peer's hybrid public key. Returns the 32-byte shared secret and the 1120-byte
    /// ciphertext. Throws for a key that is the wrong size or malformed.
    public static func encap(peerPqPublicKey: Data) throws -> (sharedSecret: Data, ct: Data) {
        guard peerPqPublicKey.count == PqIdentity.publicKeyBytes else { throw PqError.badPublicKey }
        do {
            let out = try HpkeMlkem768X25519.encap(publicKey: peerPqPublicKey)
            return (out.sharedSecret, out.enc)
        } catch {
            throw PqError.badPublicKey
        }
    }

    /// Open an encapsulation made to `identity`'s public key.
    public static func decap(identity: PqIdentity, ct: Data) throws -> Data {
        guard ct.count == ctBytes else { throw PqError.badEncapsulation }
        return try HpkeMlkem768X25519.decap(priv: identity.kemKey, enc: ct)
    }

    /// A recipient for a peer's hybrid public key. A file sealed to it is post-quantum.
    public static func recipient(pqPublicKey: Data) throws -> HybridRecipient {
        guard pqPublicKey.count == PqIdentity.publicKeyBytes else { throw PqError.badPublicKey }
        return try HybridRecipient(publicKey: pqPublicKey)
    }
}

// MARK: - Per-peer state

/// What this device holds about one paired device's key exchange (section 4). Everything here
/// except `peerPq` and `ctOut` is secret and is stored in the Keychain.
public struct PqPeer: Equatable {
    /// The peer's 1216-byte hybrid public key, once it has sent one.
    public var peerPq: Data?
    /// Our encapsulation to `peerPq`, kept so a re-send carries the same one.
    public var ctOut: Data?
    /// The secret inside `ctOut`.
    public var ssOut: Data?
    /// The secret the peer encapsulated to our key.
    public var ssIn: Data?
    /// The peer has proven it holds the pair secret. From here on the pair is post-quantum.
    public var confirmed = false
    /// The `atMs` of the last key message we sent this peer; ours only ever go up.
    public var sentAtMs: Int64 = 0
    /// The `atMs` of the last key message we accepted from this peer; older ones are replays.
    public var lastAtMs: Int64 = 0

    public init(peerPq: Data? = nil, ctOut: Data? = nil, ssOut: Data? = nil, ssIn: Data? = nil,
                confirmed: Bool = false, sentAtMs: Int64 = 0, lastAtMs: Int64 = 0) {
        self.peerPq = peerPq; self.ctOut = ctOut; self.ssOut = ssOut; self.ssIn = ssIn
        self.confirmed = confirmed; self.sentAtMs = sentAtMs; self.lastAtMs = lastAtMs
    }

    public var hasBoth: Bool { peerPq != nil && ssOut != nil && ssIn != nil }

    /// One line for a store or a backup, identical to the Android `PqPeer.encode()`.
    public func encode() -> String {
        func b(_ d: Data?) -> String { d.map { B64u.encode($0) } ?? "" }
        return ["1", b(peerPq), b(ctOut), b(ssOut), b(ssIn), confirmed ? "1" : "0", String(sentAtMs), String(lastAtMs)]
            .joined(separator: "|")
    }

    /// Parse `encode()`'s output, or nil for anything else.
    public static func decode(_ line: String) -> PqPeer? {
        let p = line.components(separatedBy: "|")
        guard p.count == 8, p[0] == "1", p[5] == "0" || p[5] == "1",
              let sent = Int64(p[6]), let last = Int64(p[7]) else { return nil }
        func d(_ s: String, _ size: Int) -> Data?? {
            if s.isEmpty { return .some(nil) }
            guard let v = B64u.decode(s), v.count == size else { return nil }
            return .some(v)
        }
        guard let pq = d(p[1], PqIdentity.publicKeyBytes), let ct = d(p[2], PqPair.ctBytes),
              let out = d(p[3], 32), let inn = d(p[4], 32) else { return nil }
        return PqPeer(peerPq: pq, ctOut: ct, ssOut: out, ssIn: inn, confirmed: p[5] == "1", sentAtMs: sent, lastAtMs: last)
    }
}

/// Per-peer post-quantum state, keyed by handle. Implementations are thread-safe: the transfer
/// paths read it from their own queues through `PqLink`.
public protocol PqPeerStore: AnyObject, Sendable {
    func get(_ handle: String) -> PqPeer?
    func put(_ peer: PqPeer, for handle: String)
    func remove(_ handle: String)
    func all() -> [String: PqPeer]
}

public final class InMemoryPqPeerStore: PqPeerStore, @unchecked Sendable {
    private var peers: [String: PqPeer] = [:]
    private let lock = NSLock()
    public init() {}
    public func get(_ handle: String) -> PqPeer? { lock.lock(); defer { lock.unlock() }; return peers[handle] }
    public func put(_ peer: PqPeer, for handle: String) { lock.lock(); peers[handle] = peer; lock.unlock() }
    public func remove(_ handle: String) { lock.lock(); peers[handle] = nil; lock.unlock() }
    public func all() -> [String: PqPeer] { lock.lock(); defer { lock.unlock() }; return peers }
}

/// The records as one JSON object (`handle: line`) in a single secret item: on a device, the
/// Keychain, through an `IdentityStore`. Loaded once and cached; every change rewrites the item.
public final class SecretPqPeerStore: PqPeerStore, @unchecked Sendable {
    private let backing: IdentityStore
    private var cache: [String: PqPeer]?
    private let lock = NSLock()

    public init(backing: IdentityStore) { self.backing = backing }

    private func load() -> [String: PqPeer] {
        if let cache { return cache }
        var out: [String: PqPeer] = [:]
        if let text = try? backing.loadSecret(), let data = text.data(using: .utf8),
           let lines = try? JSONDecoder().decode([String: String].self, from: data) {
            for (handle, line) in lines { if let peer = PqPeer.decode(line) { out[handle] = peer } }
        }
        cache = out
        return out
    }

    private func save(_ peers: [String: PqPeer]) {
        cache = peers
        guard let data = try? JSONEncoder().encode(peers.mapValues { $0.encode() }),
              let text = String(data: data, encoding: .utf8) else { return }
        try? backing.saveSecret(text)
    }

    public func get(_ handle: String) -> PqPeer? { lock.lock(); defer { lock.unlock() }; return load()[handle] }
    public func put(_ peer: PqPeer, for handle: String) { lock.lock(); defer { lock.unlock() }; var m = load(); m[handle] = peer; save(m) }
    public func remove(_ handle: String) { lock.lock(); defer { lock.unlock() }; var m = load(); m[handle] = nil; save(m) }
    public func all() -> [String: PqPeer] { lock.lock(); defer { lock.unlock() }; return load() }
}

// MARK: - What the transfer paths ask (section 6)

/// Where a paired device stands.
public enum PqMode: Equatable, Sendable {
    /// It has never sent a hybrid key: a 4.x device. The v3 forms apply.
    case classic
    /// It has sent a hybrid key but the exchange isn't finished. Nothing is sent until it is.
    case pending
    /// Both secrets are held and the peer has proven it. The v4 forms apply.
    case ready
}

/// Each paired device's post-quantum state as the transfer paths see it (PROTOCOL_v4.md section 6):
/// read straight from the peer store, so it is safe from any thread, plus the user's "require
/// post-quantum" setting. `PqLink.none` treats every peer as a 4.x device.
public final class PqLink: @unchecked Sendable {
    public static let none = PqLink()

    private let myScalar: Data
    private let myHandle: String
    private let myPqId: String
    private let store: PqPeerStore?
    private let lock = NSLock()
    private var requireFlag = false

    private init() {
        myScalar = Data(); myHandle = ""; myPqId = ""; store = nil
    }

    public init(myScalar: Data, myHandle: String, myPqPublicKey: Data, store: PqPeerStore) {
        self.myScalar = myScalar
        self.myHandle = myHandle
        self.myPqId = PqPair.pqId(handle: myHandle, pqPublicKey: myPqPublicKey)
        self.store = store
    }

    /// The user only wants post-quantum transfers (Advanced).
    public var requirePq: Bool {
        get { lock.lock(); defer { lock.unlock() }; return requireFlag }
        set { lock.lock(); requireFlag = newValue; lock.unlock() }
    }

    public func mode(_ peer: String) -> PqMode {
        guard let rec = store?.get(peer), rec.peerPq != nil else { return .classic }
        return rec.hasBoth && rec.confirmed ? .ready : .pending
    }

    /// The peer's hybrid public key, or nil if it never sent one.
    public func peerPq(_ peer: String) -> Data? { store?.get(peer)?.peerPq }

    /// The pair secret, or nil until both encapsulations are in.
    public func pairSecret(_ peer: String) -> Data? {
        guard let rec = store?.get(peer), let peerPq = rec.peerPq, let ssOut = rec.ssOut, let ssIn = rec.ssIn else { return nil }
        return try? PqPair.pairSecret(handleA: myHandle, pqIdA: myPqId, ssFromA: ssOut,
                                      handleB: peer, pqIdB: PqPair.pqId(handle: peer, pqPublicKey: peerPq), ssFromB: ssIn)
    }

    /// K5(`info`) for the pair, or nil until both encapsulations are in.
    public func k5(_ peer: String, info: String) -> Data? {
        guard let secret = pairSecret(peer) else { return nil }
        return try? PqPair.k5(myScalar: myScalar, myHandle: myHandle, peerHandle: peer, pairSecret: secret, info: info)
    }

    /// age-seal `plain` to the peer's hybrid key, or nil if it never sent one (the caller then
    /// seals to the age1 handle, as 4.x does). For the notices whose format did not change in v4.
    public func sealToHybrid(_ peer: String, plain: String) -> Data? {
        guard let peerPq = peerPq(peer), let recipient = try? PqPair.recipient(pqPublicKey: peerPq) else { return nil }
        return try? Age.encrypt(plaintext: Data(plain.utf8), to: [recipient])
    }
}

/// Both of this device's identities as one age identity, so everything it opens (PAIR frames,
/// inbox messages, transfers) may be sealed to the age1 handle or to the hybrid key.
public struct DeviceOpenIdentity: AgeIdentity {
    private let x25519: X25519Identity
    private let hybrid: HybridIdentity?

    /// `pqIdentitySecret` is the `AGE-SECRET-KEY-PQ-1...` string, or nil for the X25519 key alone.
    public init(identitySecretKey: String, pqIdentitySecret: String?) throws {
        x25519 = try X25519Identity(ageIdentity: identitySecretKey)
        hybrid = pqIdentitySecret.flatMap { try? PqIdentity(secretString: $0).hybrid }
    }

    public func unwrap(stanza: Stanza) throws -> Data? {
        if let key = try x25519.unwrap(stanza: stanza) { return key }
        return try hybrid?.unwrap(stanza: stanza)
    }
}

// MARK: - Key exchange

/// The post-quantum key exchange between paired devices (PROTOCOL_v4.md section 4). One message,
/// `RPG1`, carries each side's hybrid public key and one encapsulation to the other's. When a device
/// holds the secret it encapsulated and the one it was sent, it has the pair secret; when the peer
/// has proven the same, the pair is post-quantum.
///
///     body = "RPG1|" from "|" to "|" b64u(pqPublicKey of from) "|" b64u(ct) "|" atMs "|" confirm "|" state
///     tag  = HMAC(K("relaypony/pq/key/v1"), body)              the X25519 pair key family
///     msg  = age_seal(to, body "|" hex(tag))                   to the hybrid key once known
///
/// It runs for new pairs, word-code pairs and pairs made on 4.x alike. A 4.x device does not know
/// the prefix and drops the message, so nothing ever comes back and the pair stays as it was.
@MainActor
public final class PqExchange {

    public enum Event: Equatable {
        /// The pair with this handle is now post-quantum.
        case ready(String)
        /// This handle sent a different hybrid key than the one on record; the exchange started over.
        case keyChanged(String)
        /// This handle sent a different hybrid key and `allowKeyChange` said no. Nothing changed.
        case keyChangeRefused(String)
    }

    /// Whether a paired device may replace the hybrid key on record. The key message is tagged
    /// under the X25519 pair key, so with "require post-quantum" on the app answers no: the two
    /// devices then have to be paired again for a new key to be taken.
    public var allowKeyChange: () -> Bool = { true }

    public nonisolated static let prefix = "RPG1"
    /// How often `start` will re-send to one peer without being forced.
    public nonisolated static let startIntervalMs: Int64 = 60_000

    public var onEvent: (Event) -> Void = { _ in }

    private let myScalar: Data
    private let myHandle: String
    private let pqIdentity: PqIdentity
    private let trust: TrustStore
    private let store: PqPeerStore
    private let send: (_ peer: String, _ payload: Data) -> Void
    private let now: () -> Int64
    private let myPqId: String
    private var lastStart: [String: Int64] = [:]

    /// `send` delivers a sealed key message to a paired device by every path the app has.
    public init(myScalar: Data, myHandle: String, pqIdentity: PqIdentity, trust: TrustStore, store: PqPeerStore,
                send: @escaping (_ peer: String, _ payload: Data) -> Void,
                now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.myScalar = myScalar
        self.myHandle = myHandle
        self.pqIdentity = pqIdentity
        self.trust = trust
        self.store = store
        self.send = send
        self.now = now
        self.myPqId = PqPair.pqId(handle: myHandle, pqPublicKey: pqIdentity.publicKey)
    }

    /// True once the pair is post-quantum: both secrets held and the peer has proven it.
    public func isReady(_ peer: String) -> Bool {
        guard let rec = store.get(peer) else { return false }
        return rec.hasBoth && rec.confirmed
    }

    /// The pair secret with `peer`, or nil until both encapsulations are in.
    public func pairSecret(_ peer: String) -> Data? {
        guard let rec = store.get(peer) else { return nil }
        return derivedSecret(peer, rec)
    }

    /// Drop everything held about `peer` (it was unpaired).
    public func forget(_ peer: String) {
        store.remove(peer)
        lastStart[peer] = nil
    }

    /// Start or nudge the exchange with a paired device: sends our current key message unless the
    /// pair is already post-quantum. Safe to call often; without `force` it sends at most once a
    /// minute per peer.
    public func start(_ peer: String, force: Bool = false) {
        guard peer != myHandle, trust.isPinned(peer), !isReady(peer) else { return }
        let t = now()
        if !force, let last = lastStart[peer], t - last < Self.startIntervalMs { return }
        lastStart[peer] = t
        sendCurrent(to: peer)
    }

    /// Feed one opened `RPG1` line. Anything that is not from a paired device, not for this device,
    /// badly tagged, malformed or older than the last one accepted is dropped.
    public func onMessage(_ plain: String) {
        guard let msg = Message(plain), msg.to == myHandle, msg.from != myHandle, trust.isPinned(msg.from) else { return }
        guard let key = try? PairMessages.key(myScalar: myScalar, myHandle: myHandle, peerHandle: msg.from, info: PqPair.keyMessageInfo),
              HMAC<SHA256>.isValidAuthenticationCode(msg.tag, authenticating: Data(msg.body.utf8), using: key) else { return }

        var rec = store.get(msg.from) ?? PqPeer()
        guard msg.atMs > rec.lastAtMs else { return }                 // a replay, or out of order
        let wasReady = rec.hasBoth && rec.confirmed

        // A different hybrid key: the peer was restored or reinstalled. Start over with the new one.
        let keyChanged = rec.peerPq != nil && rec.peerPq != msg.pq
        if keyChanged {
            guard allowKeyChange() else {
                onEvent(.keyChangeRefused(msg.from))
                return
            }
            rec = PqPeer(sentAtMs: rec.sentAtMs)
        }

        // Our encapsulation to their key, made once per peer key. It also proves the key is well
        // formed: a malformed one fails here and the message is dropped before anything is stored.
        if rec.ssOut == nil {
            guard let out = try? PqPair.encap(peerPqPublicKey: msg.pq) else { return }
            rec.ssOut = out.sharedSecret
            rec.ctOut = out.ct
        }
        if keyChanged { onEvent(.keyChanged(msg.from)) }
        rec.peerPq = msg.pq
        rec.lastAtMs = msg.atMs

        // Their encapsulation to our key. A message without one is an offer: the peer holds no
        // encapsulation for us (first contact, or it lost its record), so any secret we kept from
        // an earlier one is stale.
        if let ct = msg.ct {
            if let ss = try? PqPair.decap(identity: pqIdentity, ct: ct), rec.ssIn != ss {
                rec.ssIn = ss
                rec.confirmed = false
            }
        } else if rec.ssIn != nil {
            rec.ssIn = nil
            rec.confirmed = false
        }
        // Their proof that they hold the same pair secret.
        if !rec.confirmed, let confirm = msg.confirm, let secret = derivedSecret(msg.from, rec),
           let expected = confirmTag(peer: msg.from, from: msg.from, to: myHandle, secret: secret), expected == confirm {
            rec.confirmed = true
        }
        store.put(rec, for: msg.from)
        if !wasReady, rec.hasBoth, rec.confirmed { onEvent(.ready(msg.from)) }

        // Answer until the peer says it is done. A peer that reports itself confirmed needs nothing.
        if !msg.peerConfirmed { sendCurrent(to: msg.from) }
    }

    // MARK: Building and sending

    private func sendCurrent(to peer: String) {
        var rec = store.get(peer) ?? PqPeer()
        if let peerPq = rec.peerPq, rec.ssOut == nil {
            guard let out = try? PqPair.encap(peerPqPublicKey: peerPq) else { return }
            rec.ssOut = out.sharedSecret
            rec.ctOut = out.ct
        }
        let atMs = max(now(), rec.sentAtMs + 1)
        rec.sentAtMs = atMs
        store.put(rec, for: peer)

        var confirm = ""
        if let secret = derivedSecret(peer, rec), let tag = confirmTag(peer: peer, from: myHandle, to: peer, secret: secret) {
            confirm = SignalBlob.hex(tag)
        }
        let body = [
            Self.prefix, myHandle, peer, B64u.encode(pqIdentity.publicKey), rec.ctOut.map { B64u.encode($0) } ?? "",
            String(atMs), confirm, rec.hasBoth && rec.confirmed ? "1" : "0",
        ].joined(separator: "|")
        guard let key = try? PairMessages.key(myScalar: myScalar, myHandle: myHandle, peerHandle: peer, info: PqPair.keyMessageInfo) else { return }
        let plain = body + "|" + SignalBlob.hex(PairMessages.tag(key, body))

        // Sealed to the hybrid key as soon as we have it, otherwise to the age1 handle.
        let sealed: Data?
        if let peerPq = rec.peerPq, let recipient = try? PqPair.recipient(pqPublicKey: peerPq) {
            sealed = try? Age.encrypt(plaintext: Data(plain.utf8), to: [recipient])
        } else if rec.peerPq == nil {
            sealed = try? PairMessages.seal(toHandle: peer, plain: plain)
        } else {
            sealed = nil
        }
        if let sealed { send(peer, sealed) }
    }

    private func derivedSecret(_ peer: String, _ rec: PqPeer) -> Data? {
        guard let peerPq = rec.peerPq, let ssOut = rec.ssOut, let ssIn = rec.ssIn else { return nil }
        return try? PqPair.pairSecret(handleA: myHandle, pqIdA: myPqId, ssFromA: ssOut,
                                      handleB: peer, pqIdB: PqPair.pqId(handle: peer, pqPublicKey: peerPq), ssFromB: ssIn)
    }

    /// confirm = HMAC(K5("relaypony/pq/confirm/v1"), from "|" to), from the side that sends it.
    private func confirmTag(peer: String, from: String, to: String, secret: Data) -> Data? {
        guard let key = try? PqPair.k5(myScalar: myScalar, myHandle: myHandle, peerHandle: peer,
                                       pairSecret: secret, info: PqPair.confirmInfo) else { return nil }
        return Data(HMAC<SHA256>.authenticationCode(for: Data("\(from)|\(to)".utf8), using: SymmetricKey(data: key)))
    }

    // MARK: Parsing

    private struct Message {
        let from: String
        let to: String
        let pq: Data
        let ct: Data?
        let atMs: Int64
        let confirm: Data?
        let peerConfirmed: Bool
        let body: String
        let tag: Data

        init?(_ plain: String) {
            guard let (body, tag) = try? PairMessages.splitTagged(plain) else { return nil }
            let p = body.components(separatedBy: "|")
            guard p.count == 8, p[0] == PqExchange.prefix, p[1].hasPrefix("age1"), p[2].hasPrefix("age1"),
                  let pq = B64u.decode(p[3]), pq.count == PqIdentity.publicKeyBytes,
                  let atMs = Int64(p[5]), p[7] == "0" || p[7] == "1" else { return nil }
            var ct: Data?
            if !p[4].isEmpty {
                guard let v = B64u.decode(p[4]), v.count == PqPair.ctBytes else { return nil }
                ct = v
            }
            var confirm: Data?
            if !p[6].isEmpty {
                guard let v = try? SignalBlob.unhex(p[6]), v.count == 32 else { return nil }
                confirm = v
            }
            self.from = p[1]; self.to = p[2]; self.pq = pq; self.ct = ct; self.atMs = atMs
            self.confirm = confirm; self.peerConfirmed = p[7] == "1"; self.body = body; self.tag = tag
        }
    }
}

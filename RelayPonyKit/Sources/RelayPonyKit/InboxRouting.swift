//
//  InboxRouting.swift
//  RelayPonyKit
//
//  4.0 private inboxes and mutual pairing, end to end except for the UI (PROTOCOL_v3.md sections
//  4 and 5): relay URL normalization, per-peer routes, the routing object WanTransfer consults, and
//  PairingService. The iOS twin of the Android PairingService / RelayUrls / PeerRouteStore.
//

import Foundation
import AgePonyCore

// MARK: - Relay URLs

/// Relay base URL normalization (section 1). The default relay normalizes to the empty string.
/// Matches `normalize_relay` in RelayPonyPake and the Kotlin RelayUrls.
public enum RelayUrls {
    public static let defaultRelay = "https://relaypony.app"

    public static func normalize(_ url: String) -> String {
        let t = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return "" }
        let scheme: String, rest: Substring
        if let r = t.range(of: "://") {
            scheme = t[..<r.lowerBound].lowercased(); rest = t[r.upperBound...]
        } else {
            scheme = "https"; rest = Substring(t)
        }
        var authority = String(rest.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first ?? "").lowercased()
        if let colon = authority.lastIndex(of: ":"), colon != authority.startIndex {
            let port = authority[authority.index(after: colon)...]
            if (scheme == "https" && port == "443") || (scheme == "http" && port == "80") {
                authority = String(authority[..<colon])
            }
        }
        let full = "\(scheme)://\(authority)"
        return full == defaultRelay ? "" : full
    }

    /// The URL to talk to for a normalized relay value.
    public static func base(_ normalized: String) -> URL {
        URL(string: normalized.isEmpty ? defaultRelay : normalized) ?? URL(string: defaultRelay)!
    }
}

// MARK: - Routes

public protocol PeerRouteStore: AnyObject, Sendable {
    func route(for handle: String) -> PeerRoute?
    func put(_ route: PeerRoute, for handle: String)
    func remove(_ handle: String)
    func all() -> [String: PeerRoute]
}

/// Routes in UserDefaults (thread-safe), apart from the trust store so the pinned model is unchanged.
public final class DefaultsPeerRouteStore: PeerRouteStore, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "relaypony.peerRoutes"
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func load() -> [String: PeerRoute] {
        guard let d = defaults.data(forKey: key), let m = try? JSONDecoder().decode([String: PeerRoute].self, from: d) else { return [:] }
        return m
    }
    private func save(_ m: [String: PeerRoute]) {
        if let d = try? JSONEncoder().encode(m) { defaults.set(d, forKey: key) }
    }

    public func route(for handle: String) -> PeerRoute? { lock.lock(); defer { lock.unlock() }; return load()[handle] }
    public func put(_ route: PeerRoute, for handle: String) { lock.lock(); defer { lock.unlock() }; var m = load(); m[handle] = route; save(m) }
    public func remove(_ handle: String) { lock.lock(); defer { lock.unlock() }; var m = load(); m[handle] = nil; save(m) }
    public func all() -> [String: PeerRoute] { lock.lock(); defer { lock.unlock() }; return load() }
}

public final class InMemoryPeerRouteStore: PeerRouteStore, @unchecked Sendable {
    private var m: [String: PeerRoute] = [:]
    private let lock = NSLock()
    public init() {}
    public func route(for handle: String) -> PeerRoute? { lock.lock(); defer { lock.unlock() }; return m[handle] }
    public func put(_ route: PeerRoute, for handle: String) { lock.lock(); m[handle] = route; lock.unlock() }
    public func remove(_ handle: String) { lock.lock(); m[handle] = nil; lock.unlock() }
    public func all() -> [String: PeerRoute] { lock.lock(); defer { lock.unlock() }; return m }
}

// MARK: - Routing object for WanTransfer

/// Everything WanTransfer needs to use private inboxes. Thread-safe: RelaySignaling calls it from
/// PonyDirect's thread. Without one, WanTransfer can't reach the relay at all.
public final class InboxRouting: @unchecked Sendable {
    public let routes: PeerRouteStore
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var clients: [String: RelayClient] = [:]
    private var mailboxesKnown: Bool?
    private var lanOnlyFlag = false

    /// Local network only (4.2): while true this device asks the relay nothing. The app also
    /// stops polling and sending; this is the backstop for the relay feature check.
    public var lanOnly: Bool {
        get { lock.lock(); defer { lock.unlock() }; return lanOnlyFlag }
        set { lock.lock(); lanOnlyFlag = newValue; lock.unlock() }
    }
    private let usersKey = "relaypony.inboxUsers"
    private let inboxKey = "relaypony.inboxId"

    /// This device's relay, normalized. Read on demand so a Settings change applies at once.
    public var myRelay: @Sendable () -> String
    /// Builds the sealed announcement of this device's inbox for a peer (set by the app).
    public var announcement: @Sendable (String) -> Data? = { _ in nil }

    public init(routes: PeerRouteStore = DefaultsPeerRouteStore(), defaults: UserDefaults = .standard,
                myRelay: @escaping @Sendable () -> String = { RelayUrls.normalize(RelayConfig.baseURL.absoluteString) }) {
        self.routes = routes
        self.defaults = defaults
        self.myRelay = myRelay
    }

    /// This device's private inbox, created on first use.
    public var myInboxId: String {
        lock.lock(); defer { lock.unlock() }
        if let s = defaults.string(forKey: inboxKey), InboxIds.isValid(s) { return s }
        let s = InboxIds.generate()
        defaults.set(s, forKey: inboxKey)
        return s
    }

    public func setInboxId(_ id: String) {
        guard InboxIds.isValid(id) else { return }
        lock.lock(); defaults.set(id, forKey: inboxKey); lock.unlock()
    }

    /// New inbox (Advanced, Identity); paired devices learn it on next contact.
    public func rotateInbox() {
        lock.lock(); defaults.set(InboxIds.generate(), forKey: inboxKey); defaults.removeObject(forKey: usersKey); lock.unlock()
    }

    /// Call after the relay setting changes.
    public func relayChanged() {
        lock.lock(); clients = [:]; mailboxesKnown = nil; defaults.removeObject(forKey: usersKey); lock.unlock()
    }

    public func client(for relay: String) -> RelayClient {
        lock.lock(); defer { lock.unlock() }
        if let c = clients[relay] { return c }
        let c = RelayClient(relayBase: RelayUrls.base(relay))
        clients[relay] = c
        return c
    }

    /// Whether this device's relay is known to have mailboxes. The relay's answer is cached until
    /// the relay changes. No answer is not cached: 5.0 reaches the relay through mailboxes only,
    /// so "couldn't ask" must not read as "no", or a launch with no connection would leave
    /// internet transfers off until the next launch.
    public func relayHasMailboxes() async -> Bool {
        await askRelay() == true
    }

    /// Whether to use the relay: false in local network only and once the relay is known to have
    /// no mailboxes (a 1.x relay), true otherwise, including while it hasn't answered yet.
    public func relayUsable() async -> Bool {
        if lanOnly { return false }
        return await askRelay() != false
    }

    /// The relay's answer, from the cache or by asking. Nil in local network only (not cached, so
    /// the real answer is fetched once it is turned off) and when the relay couldn't be reached.
    private func askRelay() async -> Bool? {
        if lanOnly { return nil }
        noteRelay(myRelay())
        if let known = knownMailboxes() { return known }
        let answer = await client(for: myRelay()).hasMailboxes()
        if let answer { setKnownMailboxes(answer) }
        return answer
    }

    /// True once this device's relay has answered that it has no mailboxes (a 1.x relay).
    public var relayKnownOutdated: Bool { knownMailboxes() == false }

    private var lastRelay: String?

    /// The relay setting changed since we last looked: this device's inbox now lives elsewhere, so
    /// re-check its features and announce again on next contact (section 5.3).
    private func noteRelay(_ relay: String) {
        lock.lock(); let changed = lastRelay != nil && lastRelay != relay; lastRelay = relay; lock.unlock()
        if changed { relayChanged() }
    }

    // NSLock can't be taken directly in an async function, so these small sync helpers do it.
    private func knownMailboxes() -> Bool? { lock.lock(); defer { lock.unlock() }; return mailboxesKnown }
    private func setKnownMailboxes(_ v: Bool) { lock.lock(); mailboxesKnown = v; lock.unlock() }


    public func peerUsesMyInbox(_ peer: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (defaults.stringArray(forKey: usersKey) ?? []).contains(peer)
    }

    /// Forget that `peer` reaches this device through its inbox (after unpairing).
    public func forgetPeerUsesMyInbox(_ peer: String) {
        lock.lock(); defer { lock.unlock() }
        let set = (defaults.stringArray(forKey: usersKey) ?? []).filter { $0 != peer }
        defaults.set(set, forKey: usersKey)
    }

    public func markPeerUsesMyInbox(_ peer: String) {
        lock.lock(); defer { lock.unlock() }
        var set = defaults.stringArray(forKey: usersKey) ?? []
        if !set.contains(peer) { set.append(peer); defaults.set(set, forKey: usersKey) }
    }
}

// MARK: - Pairing service

/// Mutual QR pairing and inbox sharing (sections 4 and 5.3). The app supplies `mailer`, which
/// delivers each pairing message by every path it has (the relay mailbox, and a LAN PAIR frame when
/// the peer is discovered with `pr=1`), feeds every opened inbox message to `onSealedPlain`, and
/// every PAIR frame its listener accepts to `onLanPair`. A message arriving by both paths is handled
/// once: the QR nonce and the scanner's pending request are both single use. Main actor.
@MainActor
public final class PairingService {

    public enum Event {
        case request(PairingFlow.Shower.Pending)
        case waiting(name: String, code: String, nonceB: Data)
        case paired(handle: String, name: String)
        case declined(handle: String)
        case routeUpdated(handle: String)
        /// A paired device unpaired this one (section 4.7). Its pin and route are already gone.
        case unpaired(handle: String, name: String)
    }

    /// Deliver `payload` (a sealed pairing message) to device `peer`: to `inbox` on `relay`, and over
    /// the LAN too when `peer` is discovered there.
    public typealias Mailer = (_ peer: String, _ relay: String, _ inbox: String, _ payload: Data) -> Void

    private let identity: X25519Identity
    private let myScalar: Data
    private let myHandle: String
    private let myName: () -> String
    private let myInbox: () -> String
    private let myRelay: () -> String
    private let trust: TrustStore
    private let routes: PeerRouteStore
    private let mailer: Mailer
    private let now: () -> Int64
    private let shower = PairingFlow.Shower()
    private let scanner = PairingFlow.Scanner()

    public var onEvent: (Event) -> Void = { _ in }

    /// 5.0: the post-quantum key exchange (PROTOCOL_v4.md section 4). When set, it is started for
    /// every device this service pins, fed every `RPG1` that arrives, and told when a device is
    /// forgotten. Nil keeps the 4.x behaviour exactly.
    public var pq: PqExchange?
    /// 5.0: this device's hybrid identity, so `open` also opens messages sealed to the hybrid key.
    public var pqIdentity: PqIdentity?
    /// 5.0: the inbox and unpair notices keep their v3 format and tag, but go sealed to the peer's
    /// hybrid key once it has one, so a recording can't be opened later (PROTOCOL_v4.md section 6).
    public var pqLink: PqLink = .none

    private func sealNotice(to peer: String, plain: String) throws -> Data {
        try pqLink.sealToHybrid(peer, plain: plain) ?? PairMessages.seal(toHandle: peer, plain: plain)
    }

    public init(identity: X25519Identity, myName: @escaping () -> String, myInbox: @escaping () -> String,
                myRelay: @escaping () -> String, trust: TrustStore, routes: PeerRouteStore, mailer: @escaping Mailer,
                now: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        self.identity = identity
        self.myScalar = identity.privateKey
        self.myHandle = identity.ageRecipient
        self.myName = myName
        self.myInbox = myInbox
        self.myRelay = myRelay
        self.trust = trust
        self.routes = routes
        self.mailer = mailer
        self.now = now
    }

    public func showQr() -> QrPayloadV2 {
        shower.newQr(handle: myHandle, name: myName(), inboxId: myInbox(), relay: myRelay(), nowMs: now())
    }

    public func qrRemainingMs() -> Int64 { shower.remainingMs(nowMs: now()) }

    /// Handle a scanned QR. Throws `OldPairingCodeError` for a RelayPony 3 code, and another
    /// error for anything else that isn't a pairing QR.
    public func onScanned(_ text: String) throws {
        let qr = try ScannedQr.decode(text)
        let (req, out) = try scanner.request(qr: qr, myHandle: myHandle, myName: myName(), myInbox: myInbox(),
                                             myRelay: myRelay(), nowMs: now())
        mailer(qr.recipientHandle, qr.relay, qr.inboxId, try PairMessages.seal(toHandle: qr.recipientHandle, plain: req.encode()))
        onEvent(.waiting(name: qr.deviceName, code: out.code, nonceB: out.nonceB))
    }

    public func confirm(_ pending: PairingFlow.Shower.Pending, accept: Bool) throws {
        let req = pending.request
        if accept {
            try trust.pin(handle: req.handle, name: req.name, nowMs: now())
            routes.put(PeerRoute(inboxId: req.inboxId, relay: req.relay), for: req.handle)
        }
        let ack = try PairMessages.encodeAck(.init(handleA: myHandle, handleB: req.handle, nonceB: req.nonceB, ok: accept), myScalar: myScalar)
        mailer(req.handle, req.relay, req.inboxId, try PairMessages.seal(toHandle: req.handle, plain: ack))
        if accept {
            onEvent(.paired(handle: req.handle, name: req.name))
            pq?.start(req.handle, force: true)
        }
    }

    public func cancelWaiting(nonceB: Data) { scanner.cancel(nonceB: nonceB) }

    /// Feed one opened inbox message. Returns true if it was a pairing or inbox message.
    @discardableResult
    public func onSealedPlain(_ plain: String) -> Bool {
        switch PairMessages.kind(of: plain) {
        case .pairRequest:
            if let req = try? PairMessages.PairRequest.decode(plain), let pending = shower.accept(req, myHandle: myHandle, nowMs: now()) {
                onEvent(.request(pending))
            }
        case .pairAck:
            let claimedA = plain.components(separatedBy: "|").dropFirst().first ?? ""
            guard let ack = try? PairMessages.decodeAck(plain, myScalar: myScalar, myHandle: myHandle, expectedA: claimedA),
                  let out = scanner.complete(ack, nowMs: now()) else { return true }
            if !ack.ok { onEvent(.declined(handle: ack.handleA)); return true }
            try? trust.pin(handle: out.qr.recipientHandle, name: out.qr.deviceName, nowMs: now())
            routes.put(PeerRoute(inboxId: out.qr.inboxId, relay: out.qr.relay), for: out.qr.recipientHandle)
            onEvent(.paired(handle: out.qr.recipientHandle, name: out.qr.deviceName))
            pq?.start(out.qr.recipientHandle, force: true)
        case .inbox:
            guard let a = try? PairMessages.decodeInbox(plain, myScalar: myScalar, myHandle: myHandle), trust.isPinned(a.from) else { return true }
            routes.put(PeerRoute(inboxId: a.inboxId, relay: a.relay), for: a.from)
            onEvent(.routeUpdated(handle: a.from))
        case .unpair:
            guard let u = try? PairMessages.decodeUnpair(plain, myScalar: myScalar, myHandle: myHandle),
                  let pinned = trust.get(u.from) else { return true }
            // Older than the pin: a captured notice replayed after the two paired again.
            guard u.atMs > pinned.pinnedAtEpochMs else { return true }
            forget(u.from)
            onEvent(.unpaired(handle: u.from, name: pinned.name))
        case .pqKey:
            pq?.onMessage(plain)
        case .signal, .unknown:
            return false
        }
        return true
    }

    /// Feed one PAIR frame accepted by the LAN listener. Only PAIR_REQ, PAIR_ACK, the unpair notice
    /// and (5.0) the post-quantum key message are honoured on this path; anything else (including an
    /// inbox announcement) is dropped, since the listener accepts connections from anyone on the
    /// network. The unpair notice and the key message are tagged under a pair key, so only a paired
    /// device can produce one.
    public func onLanPair(_ sealed: Data) {
        guard let plain = open(sealed) else { return }
        switch PairMessages.kind(of: plain) {
        case .pairRequest, .pairAck, .unpair, .pqKey: onSealedPlain(plain)
        default: break
        }
    }

    /// The sealed RPI1 telling `peer` this device's current inbox.
    public func inboxAnnouncement(for peer: String) throws -> Data {
        let plain = try PairMessages.encodeInbox(.init(from: myHandle, to: peer, inboxId: myInbox(), relay: myRelay()), myScalar: myScalar)
        return try sealNotice(to: peer, plain: plain)
    }

    /// The sealed RPU1 telling `peer` this device unpaired it (section 4.7). Build it before
    /// `forget`, while the peer is still pinned.
    public func unpairNotice(for peer: String) throws -> Data {
        let plain = try PairMessages.encodeUnpair(.init(from: myHandle, to: peer, atMs: now()), myScalar: myScalar)
        return try sealNotice(to: peer, plain: plain)
    }

    /// Drop `peer`'s pin and relay route on this device.
    public func forget(_ peer: String) {
        try? trust.remove(peer)
        routes.remove(peer)
        pq?.forget(peer)
    }

    public func open(_ sealed: Data) -> String? {
        var identities: [any AgeIdentity] = [identity]
        if let pqIdentity { identities.append(pqIdentity.hybrid) }
        return try? PairMessages.open(sealed, identities: identities)
    }
}

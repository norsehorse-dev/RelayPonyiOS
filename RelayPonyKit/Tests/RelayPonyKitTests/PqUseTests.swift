//
//  PqUseTests.swift
//  RelayPonyKitTests
//
//  C6: what a post-quantum pair is used for (PROTOCOL_v4.md section 6). The HELLO tag, sealed
//  signaling, the PonyDirect key, the notices and file encryption, between two devices that have
//  run the exchange, and the rules that keep a pair from sliding back to the 4.x forms. Mirrors the
//  Android PqUseTests.
//

import XCTest
import CryptoKit
import AgePonyCore
@testable import RelayPonyKit

@MainActor
final class PqUseTests: XCTestCase {

    @MainActor
    private final class Device {
        let name: String
        let x = X25519Identity.generate()
        let pq: PqIdentity
        var handle: String { x.ageRecipient }
        var scalar: Data { x.privateKey }
        let trust = InMemoryTrustStore()
        let store = InMemoryPqPeerStore()
        var outbox: [(to: String, payload: Data)] = []
        var events: [PqExchange.Event] = []
        var clock: Int64 = 1_000
        var exchange: PqExchange!
        var link: PqLink!
        var requirePq = false { didSet { link.requirePq = requirePq } }

        init(_ name: String) throws {
            self.name = name
            pq = try PqIdentity.generate()
            exchange = PqExchange(myScalar: scalar, myHandle: handle, pqIdentity: pq, trust: trust, store: store,
                                  send: { [unowned self] to, payload in self.outbox.append((to, payload)) },
                                  now: { [unowned self] in self.clock })
            exchange.onEvent = { [unowned self] in self.events.append($0) }
            exchange.allowKeyChange = { [unowned self] in !self.requirePq }
            link = PqLink(myScalar: scalar, myHandle: handle, myPqPublicKey: pq.publicKey, store: store)
        }

        var openIdentity: DeviceOpenIdentity {
            get throws { try DeviceOpenIdentity(identitySecretKey: x.ageIdentityString, pqIdentitySecret: pq.secretString) }
        }

        func open(_ sealed: Data) -> String? { try? PairMessages.open(sealed, identity: try openIdentity) }
    }

    private func pin(_ a: Device, _ b: Device) throws {
        try a.trust.pin(handle: b.handle, name: b.name, nowMs: 1)
        try b.trust.pin(handle: a.handle, name: a.name, nowMs: 1)
    }

    /// Deliver every queued key message until both outboxes are empty.
    private func deliver(_ a: Device, _ b: Device) {
        for _ in 0..<50 {
            let moving = a.outbox + b.outbox
            if moving.isEmpty { return }
            a.outbox = []; b.outbox = []
            for m in moving {
                let d = m.to == a.handle ? a : b
                d.clock += 10
                if let plain = d.open(m.payload) { d.exchange.onMessage(plain) }
            }
        }
        XCTFail("the exchange did not settle")
    }

    private func postQuantumPair() throws -> (Device, Device) {
        let a = try Device("A"), b = try Device("B")
        try pin(a, b)
        a.exchange.start(b.handle)
        deliver(a, b)
        XCTAssertEqual(a.link.mode(b.handle), .ready)
        XCTAssertEqual(b.link.mode(a.handle), .ready)
        return (a, b)
    }

    private func classicPair() throws -> (Device, Device) {
        let a = try Device("A"), b = try Device("B")
        try pin(a, b)
        return (a, b)
    }

    private func header(_ sealed: Data) -> String { String(decoding: sealed.prefix(300), as: UTF8.self) }

    private func blob(_ from: Device, _ to: Device) -> SignalBlob {
        SignalBlob(kind: .offer, from: from.handle, to: to.handle, sessionNonce: Data((0..<16).map { UInt8($0) }),
                   candidates: ["203.0.113.5:40000"])
    }

    // MARK: Modes

    func testModesFollowTheExchange() throws {
        let a = try Device("A"), b = try Device("B")
        try pin(a, b)
        XCTAssertEqual(a.link.mode(b.handle), .classic)
        XCTAssertNil(a.link.k5(b.handle, info: PqPair.helloInfo))
        a.exchange.start(b.handle)
        XCTAssertEqual(a.link.mode(b.handle), .classic)          // an unanswered offer changes nothing
        let offer = a.outbox.removeFirst()
        if let plain = b.open(offer.payload) { b.exchange.onMessage(plain) }
        XCTAssertEqual(b.link.mode(a.handle), .pending)          // B knows A speaks v4, but holds no secret yet
        XCTAssertNil(b.link.k5(a.handle, info: PqPair.helloInfo))
        deliver(a, b)
        XCTAssertEqual(a.link.mode(b.handle), .ready)
        XCTAssertEqual(a.link.k5(b.handle, info: PqPair.helloInfo), b.link.k5(a.handle, info: PqPair.helloInfo))
        XCTAssertNotNil(a.link.k5(b.handle, info: PqPair.helloInfo))
        XCTAssertNotEqual(a.link.k5(b.handle, info: PqPair.helloInfo), a.link.k5(b.handle, info: PqPair.signalMacInfo))
        XCTAssertEqual(a.link.pairSecret(b.handle), a.exchange.pairSecret(b.handle))
        XCTAssertEqual(PqLink.none.mode(b.handle), .classic)
        XCTAssertNil(PqLink.none.k5(b.handle, info: PqPair.helloInfo))
    }

    // MARK: HELLO tag

    private func hello(from d: Device, tail: @escaping @Sendable (Data) -> Data) throws -> WireProtocol.Hello {
        let name = d.name, handle = d.handle
        let frame = try MemStream.write { out in
            try WireProtocol.writeHelloV2(out, schemeId: 0x01, deviceName: name, recipientHandle: handle, caps: 0, authTail: tail)
        }
        return try WireProtocol.parseHello(frame.subdata(in: 5..<frame.count))     // skip the type byte and length
    }

    func testRph2VerifiesUnderK5_andNeverAsRph1() throws {
        let (a, b) = try postQuantumPair()
        let k5 = try XCTUnwrap(a.link.k5(b.handle, info: PqPair.helloInfo))
        let now: Int64 = 1_800_000_000_000
        let auth = try XCTUnwrap(try hello(from: a, tail: HelloAuth.signerV2(k5Hello: k5, now: { now })).auth)
        XCTAssertEqual(auth.version, 2)
        XCTAssertEqual(HelloAuth.tailBytes, 44)
        let bHello = try XCTUnwrap(b.link.k5(a.handle, info: PqPair.helloInfo))
        let bSignal = try XCTUnwrap(b.link.k5(a.handle, info: PqPair.signalMacInfo))
        XCTAssertTrue(HelloAuth.verifyV2(k5Hello: bHello, auth: auth, nowMs: now))
        XCTAssertFalse(HelloAuth.verifyV2(k5Hello: bSignal, auth: auth, nowMs: now))
        XCTAssertFalse(HelloAuth.verifyV2(k5Hello: bHello, auth: auth, nowMs: now + HelloAuth.maxSkewMs + 1))
        XCTAssertFalse(HelloAuth.verify(myScalar: b.scalar, myHandle: b.handle, claimedHandle: a.handle, auth: auth, nowMs: now))
    }

    func testRph1StillParsesAsVersion1_andDoesNotVerifyAsRph2() throws {
        let (a, b) = try postQuantumPair()
        let now: Int64 = 1_800_000_000_000
        let signer = HelloAuth.signer(myScalar: a.scalar, myHandle: a.handle, peerHandle: b.handle, now: { now })
        let auth = try XCTUnwrap(try hello(from: a, tail: signer).auth)
        XCTAssertEqual(auth.version, 1)
        XCTAssertTrue(HelloAuth.verify(myScalar: b.scalar, myHandle: b.handle, claimedHandle: a.handle, auth: auth, nowMs: now))
        XCTAssertFalse(HelloAuth.verifyV2(k5Hello: try XCTUnwrap(b.link.k5(a.handle, info: PqPair.helloInfo)), auth: auth, nowMs: now))
    }

    func testTailV2Layout() {
        let tail = HelloAuth.tailV2(k5Hello: Data((0..<32).map { UInt8($0) }), body: Data("body".utf8), timeMs: 0x0102030405060708)
        XCTAssertEqual(tail.count, 44)
        XCTAssertEqual(String(decoding: tail.prefix(4), as: UTF8.self), "RPH2")
        XCTAssertEqual(Array(tail[4..<12]), [1, 2, 3, 4, 5, 6, 7, 8])
    }

    // MARK: Sealed signaling

    func testPostQuantumPairSignalsWithRps3_toTheHybridKey() throws {
        let (a, b) = try postQuantumPair()
        let sealed = try SealedSignal.seal(blob(a, b), myScalar: a.scalar, myHandle: a.handle, pq: a.link)
        XCTAssertTrue(header(sealed).contains("-> mlkem768x25519 "))
        XCTAssertFalse(header(sealed).contains("-> X25519 "))
        XCTAssertLessThanOrEqual(sealed.count, SealedSignal.maxSealedBytes)
        let plain = try XCTUnwrap(b.open(sealed))
        XCTAssertTrue(plain.hasPrefix("RPS3|"))
        XCTAssertEqual(PairMessages.kind(of: plain), .signal)
        let back = try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle, pq: b.link)
        XCTAssertEqual(back.from, a.handle)
        XCTAssertEqual(back.candidates, ["203.0.113.5:40000"])
        XCTAssertThrowsError(try SealedSignal.parse(plain.replacingOccurrences(of: "203.0.113.5", with: "203.0.113.6"),
                                                    myScalar: b.scalar, myHandle: b.handle, pq: b.link))
    }

    func testRps2FromAPostQuantumPairIsADowngrade() throws {
        let (a, b) = try postQuantumPair()
        let classic = try SealedSignal.seal(blob(a, b), myScalar: a.scalar, myHandle: a.handle)
        let plain = try XCTUnwrap(b.open(classic))
        XCTAssertTrue(plain.hasPrefix("RPS2|"))
        XCTAssertNoThrow(try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle))     // the tag itself is fine
        XCTAssertThrowsError(try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle, pq: b.link)) {
            XCTAssertEqual($0 as? SealedSignal.SealError, .downgrade)
        }
    }

    func testClassicPairStillSignalsWithRps2_unlessPostQuantumIsRequired() throws {
        let (a, b) = try classicPair()
        let sealed = try SealedSignal.seal(blob(a, b), myScalar: a.scalar, myHandle: a.handle, pq: a.link)
        let plain = try XCTUnwrap(b.open(sealed))
        XCTAssertTrue(plain.hasPrefix("RPS2|"))
        XCTAssertEqual(try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle, pq: b.link).from, a.handle)
        b.requirePq = true
        XCTAssertThrowsError(try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle, pq: b.link))
    }

    func testRps3WithoutAPairSecretIsRefused() throws {
        let (a, b) = try postQuantumPair()
        let sealed = try SealedSignal.seal(blob(a, b), myScalar: a.scalar, myHandle: a.handle, pq: a.link)
        let plain = try XCTUnwrap(b.open(sealed))
        b.exchange.forget(a.handle)
        XCTAssertThrowsError(try SealedSignal.parse(plain, myScalar: b.scalar, myHandle: b.handle, pq: b.link))
    }

    // MARK: PonyDirect key

    func testStreamKeyIsK5ForAPostQuantumPair_andTheOldKeyOtherwise() throws {
        let (a, b) = try postQuantumPair()
        let ka = PonyPeerKeyProvider(myScalar: a.scalar, myHandle: a.handle, pq: a.link).pairKey(forPeer: b.handle)
        let kb = PonyPeerKeyProvider(myScalar: b.scalar, myHandle: b.handle, pq: b.link).pairKey(forPeer: a.handle)
        XCTAssertNotNil(ka)
        XCTAssertEqual(ka, kb)
        XCTAssertEqual(ka, a.link.k5(b.handle, info: PqPair.peerKeyInfo))
        XCTAssertNotEqual(ka, PonyPeerKeyProvider(myScalar: a.scalar, myHandle: a.handle).pairKey(forPeer: b.handle))

        let (c, d) = try classicPair()
        XCTAssertEqual(PonyPeerKeyProvider(myScalar: c.scalar, myHandle: c.handle, pq: c.link).pairKey(forPeer: d.handle),
                       PonyPeerKeyProvider(myScalar: d.scalar, myHandle: d.handle).pairKey(forPeer: c.handle))
    }

    // MARK: Notices

    func testInboxAndUnpairNoticesGoToTheHybridKey_andStillParse() throws {
        let (a, b) = try postQuantumPair()
        func service(_ d: Device) -> PairingService {
            let s = PairingService(identity: d.x, myName: { d.name }, myInbox: { InboxIds.generate() }, myRelay: { "" },
                                   trust: d.trust, routes: InMemoryPeerRouteStore(), mailer: { _, _, _, _ in }, now: { 5_000 })
            s.pq = d.exchange
            s.pqIdentity = d.pq
            s.pqLink = d.link
            return s
        }
        let sa = service(a), sb = service(b)
        for notice in [try sa.inboxAnnouncement(for: b.handle), try sa.unpairNotice(for: b.handle)] {
            XCTAssertTrue(header(notice).contains("-> mlkem768x25519 "))
            XCTAssertFalse(header(notice).contains("-> X25519 "))
        }
        var events: [PairingService.Event] = []
        sb.onEvent = { events.append($0) }
        sb.onSealedPlain(try XCTUnwrap(sb.open(try sa.inboxAnnouncement(for: b.handle))))
        sb.onSealedPlain(try XCTUnwrap(sb.open(try sa.unpairNotice(for: b.handle))))
        XCTAssertTrue(events.contains { if case .routeUpdated = $0 { return true }; return false })
        XCTAssertTrue(events.contains { if case .unpaired = $0 { return true }; return false })
        XCTAssertFalse(b.trust.isPinned(a.handle))
        XCTAssertNil(b.store.get(a.handle))                      // forgetting drops the pair secret too

        // To a 4.x peer they are sealed to the handle, as before.
        let (c, d) = try classicPair()
        XCTAssertTrue(header(try service(c).inboxAnnouncement(for: d.handle)).contains("-> X25519 "))
    }

    // MARK: Opening with both identities

    func testOneIdentityOpensFilesSealedToEitherKey() throws {
        let d = try Device("D")
        let plain = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let toHandle = try Age.encrypt(plaintext: plain, to: [try X25519Recipient(ageRecipient: d.handle)])
        let toHybrid = try Age.encrypt(plaintext: plain, to: [try PqPair.recipient(pqPublicKey: d.pq.publicKey)])
        let both = try d.openIdentity
        XCTAssertEqual(try Age.decrypt(ciphertext: toHandle, identities: [both]), plain)
        XCTAssertEqual(try Age.decrypt(ciphertext: toHybrid, identities: [both]), plain)
        // The X25519 key alone, or someone else's hybrid key, does not open the hybrid file.
        let alone = try DeviceOpenIdentity(identitySecretKey: d.x.ageIdentityString, pqIdentitySecret: nil)
        XCTAssertThrowsError(try Age.decrypt(ciphertext: toHybrid, identities: [alone]))
        let other = try DeviceOpenIdentity(identitySecretKey: d.x.ageIdentityString, pqIdentitySecret: try PqIdentity.generate().secretString)
        XCTAssertThrowsError(try Age.decrypt(ciphertext: toHybrid, identities: [other]))
        XCTAssertEqual(try Age.decrypt(ciphertext: toHandle, identities: [alone]), plain)
    }

    // MARK: Key changes

    func testWithPostQuantumRequired_aNewHybridKeyIsRefused() throws {
        let (a, b) = try postQuantumPair()
        let secret = a.exchange.pairSecret(b.handle)
        a.requirePq = true

        // B comes back with the same X25519 identity and pins but a different hybrid key.
        var sent: [(String, Data)] = []
        let b2 = PqExchange(myScalar: b.scalar, myHandle: b.handle, pqIdentity: try PqIdentity.generate(), trust: b.trust,
                            store: InMemoryPqPeerStore(), send: { to, payload in sent.append((to, payload)) },
                            now: { b.clock + 60_000 })
        b2.start(a.handle)
        a.clock += 60_000
        if let plain = a.open(try XCTUnwrap(sent.first).1) { a.exchange.onMessage(plain) }

        XCTAssertEqual(a.events.last, .keyChangeRefused(b.handle))
        XCTAssertEqual(a.link.peerPq(b.handle), b.pq.publicKey)                 // the key on record is untouched
        XCTAssertEqual(a.exchange.pairSecret(b.handle), secret)
        XCTAssertEqual(a.link.mode(b.handle), .ready)
        XCTAssertTrue(a.outbox.isEmpty)                                         // and nothing was answered
    }
}

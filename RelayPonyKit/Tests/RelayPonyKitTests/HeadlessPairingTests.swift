//
//  HeadlessPairingTests.swift
//  RelayPonyKitTests
//
//  P1 exit test: two complete clients pair over a relay with no UI, against an in-memory stand-in
//  with the relay 2.0 mailbox contract. RelayPony-Relay's tests/e2e_pairing.py runs the same flow
//  against the real PHP relay. Mirrors the Android HeadlessPairingTests.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

@MainActor
final class HeadlessPairingTests: XCTestCase {

    /// relay -> mailbox -> queued payloads, delete-on-fetch.
    private final class FakeRelays {
        var boxes: [String: [String: [Data]]] = [:]
        func send(_ relay: String, _ inbox: String, _ payload: Data) { boxes[relay, default: [:]][inbox, default: []].append(payload) }
        func poll(_ relay: String, _ inbox: String) -> [Data] {
            let q = boxes[relay]?[inbox] ?? []
            boxes[relay]?[inbox] = []
            return q
        }
    }

    @MainActor
    private final class Client {
        let identity = X25519Identity.generate()
        var handle: String { identity.ageRecipient }
        var inbox = InboxIds.generate()
        let relay: String
        let trust = InMemoryTrustStore()
        let routes = InMemoryPeerRouteStore()
        var events: [PairingService.Event] = []
        var clock: Int64 = 0
        let relays: FakeRelays
        var service: PairingService!

        init(_ name: String, relay: String, relays: FakeRelays) {
            self.relay = relay
            self.relays = relays
            service = PairingService(identity: identity, myName: { name }, myInbox: { [unowned self] in self.inbox },
                                     myRelay: { relay }, trust: trust, routes: routes,
                                     mailer: { _, r, box, payload in relays.send(r, box, payload) },
                                     now: { [unowned self] in self.clock })
            service.onEvent = { [unowned self] in self.events.append($0) }
        }

        @discardableResult
        func pump() -> Int {
            let got = relays.poll(relay, inbox)
            for sealed in got { if let plain = service.open(sealed) { service.onSealedPlain(plain) } }
            return got.count
        }
    }

    private func pending(_ c: Client) -> PairingFlow.Shower.Pending? {
        for e in c.events { if case .request(let p) = e { return p } }
        return nil
    }

    func testQrPairing_endToEnd_onDifferentRelays() throws {
        let relays = FakeRelays()
        let a = Client("Phone A", relay: "", relays: relays)
        let b = Client("Tablet B", relay: "https://relay.example.com", relays: relays)

        try b.service.onScanned(try a.service.showQr().encode())
        guard case .waiting(_, let bCode, _) = b.events.first else { return XCTFail("B should be waiting") }
        XCTAssertEqual(a.pump(), 1)
        let p = try XCTUnwrap(pending(a))
        XCTAssertEqual(p.code, bCode)

        try a.service.confirm(p, accept: true)
        XCTAssertEqual(b.pump(), 1)
        XCTAssertTrue(a.trust.isPinned(b.handle) && b.trust.isPinned(a.handle))
        XCTAssertEqual(a.routes.route(for: b.handle), PeerRoute(inboxId: b.inbox, relay: "https://relay.example.com"))
        XCTAssertEqual(b.routes.route(for: a.handle), PeerRoute(inboxId: a.inbox, relay: ""))
    }

    func testDeclineLeavesBothUnpinned() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays)
        try b.service.onScanned(try a.service.showQr().encode())
        a.pump()
        try a.service.confirm(try XCTUnwrap(pending(a)), accept: false)
        b.pump()
        XCTAssertFalse(a.trust.isPinned(b.handle) || b.trust.isPinned(a.handle))
        if case .declined = b.events.last {} else { XCTFail("B should see a decline") }
    }

    func testAttackerWhoSawTheQr_cantMatchTheCode() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays), m = Client("M", relay: "", relays: relays)
        let qr = try a.service.showQr().encode()
        try m.service.onScanned(qr)
        try b.service.onScanned(qr)
        a.pump()
        let requests = a.events.filter { if case .request = $0 { return true } else { return false } }
        XCTAssertEqual(requests.count, 1)
        guard case .waiting(_, let bCode, _) = b.events.first else { return XCTFail() }
        XCTAssertNotEqual(try XCTUnwrap(pending(a)).code, bCode)
    }

    func testScreenshotOfAnOldQr_cantPair() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays)
        let old = try a.service.showQr().encode()
        a.clock = PairingFlow.validityMs + 1
        b.clock = a.clock
        try b.service.onScanned(old)
        a.pump()
        XCTAssertNil(pending(a))
    }

    func testInboxAnnouncement_updatesRouteForPinnedPeersOnly() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays), m = Client("M", relay: "", relays: relays)
        try b.service.onScanned(try a.service.showQr().encode()); a.pump()
        try a.service.confirm(try XCTUnwrap(pending(a)), accept: true); b.pump()

        a.inbox = InboxIds.generate()
        relays.send("", b.inbox, try a.service.inboxAnnouncement(for: b.handle))
        relays.send("", b.inbox, try m.service.inboxAnnouncement(for: b.handle))
        b.pump()
        XCTAssertEqual(b.routes.route(for: a.handle), PeerRoute(inboxId: a.inbox, relay: ""))
        XCTAssertNil(b.routes.route(for: m.handle))
    }

    /// Pair `a` (shows the QR) with `b` (scans it) over the fake relays.
    private func pair(_ a: Client, _ b: Client) throws {
        a.events.removeAll()
        try b.service.onScanned(try a.service.showQr().encode()); a.pump()
        try a.service.confirm(try XCTUnwrap(pending(a)), accept: true); b.pump()
        XCTAssertTrue(a.trust.isPinned(b.handle) && b.trust.isPinned(a.handle))
    }

    func testUnpair_removesBothSides() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "https://relay.example.com", relays: relays)
        a.clock = 1_000; b.clock = 1_000
        try pair(a, b)

        a.clock = 2_000
        let notice = try a.service.unpairNotice(for: b.handle)
        let route = try XCTUnwrap(a.routes.route(for: b.handle))
        a.service.forget(b.handle)
        relays.send(route.relay, route.inboxId, notice)
        XCTAssertFalse(a.trust.isPinned(b.handle))
        XCTAssertNil(a.routes.route(for: b.handle))

        b.clock = 2_000
        XCTAssertEqual(b.pump(), 1)
        XCTAssertFalse(b.trust.isPinned(a.handle))
        XCTAssertNil(b.routes.route(for: a.handle))
        guard case .unpaired(let h, let name) = b.events.last else { return XCTFail("B should see the unpair") }
        XCTAssertEqual(h, a.handle)
        XCTAssertEqual(name, "A")
    }

    func testUnpairNotice_replayedAfterRepairing_isIgnored() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays)
        a.clock = 1_000; b.clock = 1_000
        try pair(a, b)
        a.clock = 2_000; b.clock = 2_000
        let old = try a.service.unpairNotice(for: b.handle)
        relays.send("", b.inbox, old); b.pump()
        XCTAssertFalse(b.trust.isPinned(a.handle))

        // They pair again later; someone replays the captured notice.
        a.clock = 3_000; b.clock = 3_000
        a.service.forget(b.handle)
        try pair(a, b)
        relays.send("", b.inbox, old); b.pump()
        XCTAssertTrue(b.trust.isPinned(a.handle))
    }

    func testUnpairNotice_fromAnUnpairedDevice_isIgnored() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays), m = Client("M", relay: "", relays: relays)
        try pair(a, b)
        m.clock = 10_000; b.clock = 10_000
        relays.send("", b.inbox, try m.service.unpairNotice(for: b.handle))
        b.pump()
        XCTAssertTrue(b.trust.isPinned(a.handle))
    }

    func testUnpairNotice_isHonouredOnTheLanPath() throws {
        let relays = FakeRelays()
        let a = Client("A", relay: "", relays: relays), b = Client("B", relay: "", relays: relays)
        a.clock = 1_000; b.clock = 1_000
        try pair(a, b)
        a.clock = 2_000; b.clock = 2_000
        b.service.onLanPair(try a.service.unpairNotice(for: b.handle))
        XCTAssertFalse(b.trust.isPinned(a.handle))
    }

    func testRelayUrls() {
        XCTAssertEqual(RelayUrls.normalize(""), "")
        XCTAssertEqual(RelayUrls.normalize("https://relaypony.app"), "")
        XCTAssertEqual(RelayUrls.normalize("HTTPS://RelayPony.app:443/api/signal"), "")
        XCTAssertEqual(RelayUrls.normalize("https://Relay.Example.com/"), "https://relay.example.com")
        XCTAssertEqual(RelayUrls.normalize("https://relay.example.com:8443"), "https://relay.example.com:8443")
        XCTAssertEqual(RelayUrls.normalize("relay.example.com"), "https://relay.example.com")
    }

    func testBackupCarriesInboxAndRoutes() throws {
        let id = X25519Identity.generate()
        let inbox = InboxIds.generate()
        let route = PeerRoute(inboxId: InboxIds.generate(), relay: "https://relay.example.com")
        let peer = X25519Identity.generate().ageRecipient
        let data = try IdentityBackup.export(passphrase: "pw", identitySecret: id.ageIdentityString,
                                             devices: [PinnedDevice(recipientHandle: peer, name: "Tablet", pinnedAtEpochMs: 1)],
                                             inboxId: inbox, routes: [peer: route])
        let back = try IdentityBackup.importBackup(passphrase: "pw", data: data)
        XCTAssertEqual(back.inboxId, inbox)
        XCTAssertEqual(back.routes[peer], route)
        let plain = try IdentityBackup.export(passphrase: "pw", identitySecret: id.ageIdentityString, devices: [])
        XCTAssertNil(try IdentityBackup.importBackup(passphrase: "pw", data: plain).inboxId)
    }

    func testRelayPony3Qr_isRefused_andPinsNothing() throws {
        let relays = FakeRelays()
        let b = Client("Phone B", relay: "", relays: relays)
        let oldHandle = X25519Identity.generate().ageRecipient
        XCTAssertThrowsError(try b.service.onScanned("RP1|01|\(oldHandle)|Old+Phone")) { XCTAssertTrue($0 is OldPairingCodeError) }
        XCTAssertTrue(b.events.isEmpty)
        XCTAssertFalse(b.trust.isPinned(oldHandle))
    }
}

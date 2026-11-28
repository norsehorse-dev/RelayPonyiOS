//
//  LanPairingTests.swift
//  RelayPonyKitTests
//
//  LAN pairing (PROTOCOL_v3 section 4.5): the PAIR frame, the listener's first-frame branch, the
//  `pr` TXT key, and de-duplication when the same message also arrives through the relay. Runs on
//  in-memory streams; the Android LanPairingTests cover the same ground over loopback sockets.
//

import XCTest
import AgePonyCore
@testable import RelayPonyKit

private final class LanTestSink: FileSink {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rp-lan-\(UUID().uuidString)")
    private(set) var urls: [URL] = []
    init() { try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    func makeDestinationURL(for entry: FileEntry) throws -> URL { directory.appendingPathComponent(FileNames.sanitize(entry.name)) }
    func didReceive(_ entry: FileEntry, at url: URL) throws { urls.append(url) }
}

@MainActor
final class LanPairingTests: XCTestCase {

    // MARK: - Listener branch

    func testPairFrame_isClassifiedAsPair() throws {
        let sealed = Data("age-encryption.org/v1 stand-in".utf8)
        let wire = try MemStream.write { try LanPair.write(sealed, to: $0) }
        XCTAssertEqual(wire.first, 0x08)
        guard case .pair(let got) = try LanPair.classify(MemStream.reader(wire)) else { return XCTFail("expected PAIR") }
        XCTAssertEqual(got, sealed)
    }

    func testSession_passesThroughTheBranchUntouched() throws {
        let identity = X25519Identity.generate()
        let recipient = try X25519Recipient(ageRecipient: identity.ageRecipient)
        let body = Data((0..<150_000).map { UInt8($0 % 251) })
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("rp-lan-src-\(UUID().uuidString)")
        try body.write(to: src)
        let wire = try MemStream.write { out in
            try Session.send(recipients: [recipient], deviceName: "sender", senderRecipientHandle: identity.ageRecipient,
                             files: [OutgoingFile(name: "f.bin", mime: "application/octet-stream", size: Int64(body.count), url: src)],
                             out: out)
        }
        guard case .session(let reader) = try LanPair.classify(MemStream.reader(wire)) else { return XCTFail("expected a session") }
        let sink = LanTestSink()
        let result = try Session.receive(identity: identity, input: reader, sink: sink)
        XCTAssertEqual(result.senderName, "sender")
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(sink.urls.first)), body)
    }

    func testOversizedPairFrame_isClosedNotThrown() throws {
        var wire = Data([WireProtocol.pair])
        let len = UInt32(WireProtocol.maxPairPayload + 1)
        wire.append(contentsOf: [UInt8(len >> 24), UInt8((len >> 16) & 0xff), UInt8((len >> 8) & 0xff), UInt8(len & 0xff)])
        guard case .closed = try LanPair.classify(MemStream.reader(wire)) else { return XCTFail("expected closed") }
        XCTAssertThrowsError(try LanPair.write(Data(count: WireProtocol.maxPairPayload + 1), to: OutputStream.toMemory()))
    }

    func testEmptyConnection_isClosed() throws {
        guard case .closed = try LanPair.classify(MemStream.reader(Data())) else { return XCTFail("expected closed") }
    }

    // MARK: - Discovery

    func testPrKey_isAdvertisedOnlyWhenAsked_andParsed() {
        let plain = DiscoveryTXT.record(deviceName: "a", recipientHandle: "age1x")
        XCTAssertNil(plain[DiscoveryTXT.pairKey], "a 4.0 build that can't take PAIR must look exactly like 3.x")
        XCTAssertFalse(DiscoveryTXT.pairCapable(from: plain))
        let flagged = DiscoveryTXT.record(deviceName: "a", recipientHandle: "age1x", pairCapable: true)
        XCTAssertEqual(flagged["pr"], "1")
        XCTAssertTrue(DiscoveryTXT.pairCapable(from: flagged))
        XCTAssertFalse(DiscoveryTXT.pairCapable(from: ["pr": "0"]))
    }

    // MARK: - Pairing over the LAN path

    @MainActor
    private final class Device {
        let identity = X25519Identity.generate()
        var handle: String { identity.ageRecipient }
        let inbox = InboxIds.generate()
        let trust = InMemoryTrustStore()
        let routes = InMemoryPeerRouteStore()
        var events: [PairingService.Event] = []
        var service: PairingService!
        /// PAIR connections that reached this device's "listener", as raw wire bytes.
        var lanWire: [Data] = []
        /// Relay copies addressed to this device's inbox.
        var relayCopies: [Data] = []

        init(_ name: String, deliver: @escaping (_ peer: String, _ inbox: String, _ payload: Data) -> Void) {
            service = PairingService(identity: identity, myName: { name }, myInbox: { [unowned self] in self.inbox },
                                     myRelay: { "" }, trust: trust, routes: routes,
                                     mailer: { peer, _, box, payload in deliver(peer, box, payload) })
            service.onEvent = { [unowned self] in self.events.append($0) }
        }

        /// Run every queued LAN connection through the listener branch, as TransferService does.
        func pumpLan() throws {
            let wires = lanWire; lanWire = []
            for w in wires { if case .pair(let sealed) = try LanPair.classify(MemStream.reader(w)) { service.onLanPair(sealed) } }
        }

        func pumpRelay() {
            let copies = relayCopies; relayCopies = []
            for s in copies { if let plain = service.open(s) { service.onSealedPlain(plain) } }
        }
    }

    private func makePair(alsoRelay: Bool) -> (Device, Device) {
        var byHandle: [String: Device] = [:]
        let deliver: (String, String, Data) -> Void = { peer, _, payload in
            guard let d = byHandle[peer] else { return }
            if let wire = try? MemStream.write({ try LanPair.write(payload, to: $0) }) { d.lanWire.append(wire) }
            if alsoRelay { d.relayCopies.append(payload) }
        }
        let a = Device("Phone A", deliver: deliver), b = Device("Tablet B", deliver: deliver)
        byHandle[a.handle] = a; byHandle[b.handle] = b
        return (a, b)
    }

    private func pending(_ d: Device) -> PairingFlow.Shower.Pending? {
        for e in d.events { if case .request(let p) = e { return p } }
        return nil
    }

    func testQrPairing_overLanOnly() throws {
        let (a, b) = makePair(alsoRelay: false)
        try b.service.onScanned(try a.service.showQr().encode())
        guard case .waiting(_, let bCode, _) = b.events.first else { return XCTFail("B should be waiting") }
        try a.pumpLan()
        let p = try XCTUnwrap(pending(a))
        XCTAssertEqual(p.code, bCode)
        try a.service.confirm(p, accept: true)
        try b.pumpLan()
        XCTAssertTrue(a.trust.isPinned(b.handle) && b.trust.isPinned(a.handle))
        XCTAssertEqual(b.routes.route(for: a.handle), PeerRoute(inboxId: a.inbox, relay: ""))
    }

    func testSameMessageByLanAndRelay_isHandledOnce() throws {
        let (a, b) = makePair(alsoRelay: true)
        try b.service.onScanned(try a.service.showQr().encode())
        try a.pumpLan(); a.pumpRelay()
        XCTAssertEqual(a.events.filter { if case .request = $0 { return true }; return false }.count, 1)
        try a.service.confirm(try XCTUnwrap(pending(a)), accept: true)
        try b.pumpLan(); b.pumpRelay()
        XCTAssertEqual(b.events.filter { if case .paired = $0 { return true }; return false }.count, 1)
    }

    func testInboxAnnouncementOverLan_isIgnored() throws {
        let (a, b) = makePair(alsoRelay: false)
        try a.trust.pin(handle: b.handle, name: "B", nowMs: 0)
        a.service.onLanPair(try b.service.inboxAnnouncement(for: a.handle))
        XCTAssertNil(a.routes.route(for: b.handle))
    }
}
